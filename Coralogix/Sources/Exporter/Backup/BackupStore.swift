//
//  BackupStore.swift
//  Coralogix
//

import Foundation
import CoralogixInternal

/// Appends bytes to a file, cuts a file back to a length, and replaces a whole file. A protocol
/// so tests can make a write fail the way a full disk does.
protocol BackupFileWriting {
    func append(_ data: Data, to url: URL) throws
    func truncate(_ url: URL, to length: UInt64)
    func replace(_ url: URL, with data: Data) throws
}

/// POSIX calls, because `FileHandle.write(_:)` raises an Objective-C exception on a full disk and
/// its throwing replacement needs iOS 13.4.
struct PosixFileWriter: BackupFileWriting {
    func append(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_APPEND)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                guard let base = buffer.baseAddress else { return }
                let written = write(descriptor, base.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += written
            }
        }
    }

    func truncate(_ url: URL, to length: UInt64) {
        _ = Darwin.truncate(url.path, off_t(length))
    }

    /// Readable from the first unlock on, like the crash store's files.
    func replace(_ url: URL, with data: Data) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The events sessions keep to send later, one session per pair of files: `<session>.jsonl`, one
/// final encoded event per line, and `<session>.meta.json`, whether the session has had its error
/// and how far its delivery got.
///
/// Keeps final events — after URL masking and every `beforeSend` — so sending them never needs the
/// customer's callbacks again. Disk comes first so that what is kept survives a crash or a kill;
/// memory stays flat however many events a session keeps.
///
/// Best effort: a write that fails is cut back to the last whole event and the rest of the session
/// is kept in memory. Which events a session keeps, how many, and when they are to be sent is for
/// the caller to decide.
///
/// Thread safety: everything is guarded by `lock`. A caller whose own state must change together
/// with a session's takes the same lock. It is not reentrant: with it held, only the functions
/// named `...Locked` may be called.
final class BackupStore {
    private static let eventsExtension = "jsonl"
    private static let metadataSuffix = ".meta.json"
    private static let newline = Data([0x0A])

    struct Metadata: Codable, Equatable {
        let sessionId: String
        /// The store instance that wrote it: another one's file is a leftover of an earlier launch
        /// or SDK instance.
        let owner: String
        let createdAt: Date
        var triggered: Bool
        /// Bytes of the events file already delivered or refused for good.
        var sentOffset: UInt64
        var failedUploads: Int
        /// Its error is one whose stored copy was answered as delivered once it was held (an ANR
        /// whose hang recovered): this file is that error's only copy. Optional so a file
        /// written without it still decodes.
        var holdsDeliveredError: Bool?

        /// Given up on, as a stored crash is: after 16 counted failures or 7 days.
        func isExpired(at now: Date) -> Bool {
            failedUploads >= CrashDeliveryScheduler.maxFailedUploads
                || now.timeIntervalSince(createdAt) > CrashDeliveryScheduler.maxAge
        }
    }

    /// Up to one request of a session's events, oldest first.
    struct Chunk {
        let sessionId: String
        let events: [[String: Any]]
        /// Where the file's next unsent event starts once this chunk is done; nil for a chunk of
        /// the in-memory part.
        let fileEndOffset: UInt64?
        let memoryCount: Int
    }

    struct Session {
        var metadata: Metadata
        var eventCount = 0
        var byteCount = 0
        /// Bytes this instance has appended to the events file, so a failed write is cut back
        /// without asking the file system.
        var fileLength: UInt64 = 0
        var fileCreated = false
        /// Set while the metadata on disk is behind `metadata`.
        var metadataUnsaved = false
        /// What the disk last recorded; nil while it records nothing.
        var saved: Metadata?
        /// Set once a write failed: the rest of the session is kept in memory.
        var diskFailed = false
        var memory: [Data] = []
        var memoryBytes = 0
    }

    let directory: URL
    let owner = UUID().uuidString.lowercased()
    private let writer: BackupFileWriting
    let lock = NSLock()
    private var sessions: [String: Session] = [:]

    init(directory: URL, writer: BackupFileWriting = PosixFileWriter()) {
        self.directory = directory
        self.writer = writer
        Ownership.lock.lock()
        Ownership.liveOwners.insert(owner)
        Ownership.lock.unlock()
    }

    deinit {
        relinquish()
    }

    // MARK: - Ownership

    /// Which stores are in use in this process, and the leftovers each adopted, across SDK
    /// instances: an SDK initialized again without `shutdown()` leaves the earlier one running,
    /// and what it keeps or adopted is not a leftover until it lets go.
    private enum Ownership {
        static let lock = NSLock()
        static var liveOwners: Set<String> = []
        /// Session id to the owner of the store that adopted it.
        static var adopted: [String: String] = [:]
    }

    /// This instance is done with its files: a later one may adopt what is left of them. Called
    /// once its sender has stopped, and when it is freed.
    func relinquish() {
        Ownership.lock.lock()
        defer { Ownership.lock.unlock() }
        Ownership.liveOwners.remove(owner)
        Ownership.adopted = Ownership.adopted.filter { $0.value != owner }
    }

    /// Whether another store of this process still has `metadata`'s session. Called with
    /// `Ownership.lock` held.
    private func isOwnedElsewhereLocked(_ metadata: Metadata) -> Bool {
        let holder = Ownership.adopted[metadata.sessionId]
        return (metadata.owner != owner && Ownership.liveOwners.contains(metadata.owner))
            || (holder != nil && holder != owner)
    }

    // MARK: - Sessions

    func sessionLocked(_ sessionId: String) -> Session? {
        sessions[sessionId]
    }

    func sessionsLocked() -> [Session] {
        Array(sessions.values)
    }

    /// Records `session` as it is now; a changed copy counts only once it is put back here.
    func updateLocked(_ session: Session) {
        sessions[session.metadata.sessionId] = session
    }

    /// A session that keeps nothing yet. Not tracked until `updateLocked`.
    func newSessionLocked(_ sessionId: String) -> Session {
        Session(metadata: Metadata(sessionId: sessionId, owner: owner, createdAt: Date(), triggered: false,
                                   sentOffset: 0, failedUploads: 0))
    }

    func metadata(of sessionId: String) -> Metadata? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[sessionId]?.metadata
    }

    func remove(_ sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        removeLocked(sessionId)
    }

    func removeLocked(_ sessionId: String) {
        sessions.removeValue(forKey: sessionId)
        deleteFilesLocked(sessionId)
        Ownership.lock.lock()
        if Ownership.adopted[sessionId] == owner { Ownership.adopted.removeValue(forKey: sessionId) }
        Ownership.lock.unlock()
    }

    // MARK: - Keeping

    /// Appends `event` to the session's file, or to its memory once a write has failed there.
    func appendLocked(_ event: Data, to session: inout Session) {
        if !session.diskFailed && !writeToDiskLocked(event, to: &session) {
            session.diskFailed = true
        }
        if session.diskFailed {
            session.memory.append(event)
            session.memoryBytes += event.count
        }
        countLocked(event, in: &session)
    }

    /// Appends `event` to the session's file only. Returns whether it was written there.
    func appendToDiskLocked(_ event: Data, to session: inout Session) -> Bool {
        guard writeToDiskLocked(event, to: &session) else { return false }
        countLocked(event, in: &session)
        return true
    }

    /// Takes `event`, the last one `appendToDiskLocked` wrote, back out of the session's file.
    func removeLastFromDiskLocked(_ event: Data, of session: inout Session) {
        let line = event.count + 1
        session.fileLength -= UInt64(line)
        writer.truncate(eventsURL(of: session.metadata.sessionId), to: session.fileLength)
        session.eventCount -= 1
        session.byteCount -= line
    }

    private func countLocked(_ event: Data, in session: inout Session) {
        session.eventCount += 1
        session.byteCount += event.count + 1
    }

    /// Returns whether the write reached disk. A failed one is cut back to the last whole event.
    private func writeToDiskLocked(_ event: Data, to session: inout Session) -> Bool {
        let fileURL = eventsURL(of: session.metadata.sessionId)
        do {
            if !session.fileCreated {
                if session.metadata.owner != owner, let length = existingFileLength(fileURL) {
                    // An earlier launch's file: what it holds stays, and this event goes after it.
                    session.fileLength = length
                } else {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    // The metadata first: another instance adopting leftovers deletes an events
                    // file it finds without one.
                    try writeMetadataLocked(session.metadata)
                    try writer.replace(fileURL, with: Data())
                    session.saved = session.metadata
                }
                session.fileCreated = true
            }
            let line = event + Self.newline
            try writer.append(line, to: fileURL)
            session.fileLength += UInt64(line.count)
            return true
        } catch {
            writer.truncate(fileURL, to: session.fileLength)
            Log.e("[BackupStore] could not write a held event (\(error)) — holding the rest of session \(session.metadata.sessionId) in memory")
            return false
        }
    }

    /// Writes the metadata, trying once more on failure, and records whether it reached disk.
    func saveMetadataLocked(_ session: inout Session) {
        let hasFile = session.fileCreated || session.metadata.owner != owner
        guard hasFile else { return }
        let saved = (try? writeMetadataLocked(session.metadata)) != nil
            || (try? writeMetadataLocked(session.metadata)) != nil
        if saved {
            session.saved = session.metadata
        } else {
            Log.e("[BackupStore] could not save the state of session \(session.metadata.sessionId)")
        }
        session.metadataUnsaved = !saved
    }

    // MARK: - Sending

    /// Whether `sessionId`'s next request may be sent, writing its metadata again first if the
    /// disk is behind. It may unless a restart could send a request delivered now a second
    /// time: the disk records the trigger but an older cursor, and the next request comes from
    /// the file. While the disk still reads as a session without an error, a restart deletes it,
    /// so a full disk does not stop the sending; nor does a failure count it could not save. Nor
    /// does a file fully sent: `commit` already deleted it, and what comes next is from memory.
    func maySend(of sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[sessionId], session.metadataUnsaved else { return true }
        saveMetadataLocked(&session)
        sessions[sessionId] = session
        guard session.metadataUnsaved, let saved = session.saved, saved.triggered else { return true }
        return saved.sentOffset == session.metadata.sentOffset || isFileSentLocked(session)
    }

    /// `fileLength` counts only what this instance appended: an adopted file's length is unknown.
    private func isFileSentLocked(_ session: Session) -> Bool {
        let knowsFileLength = session.diskFailed || session.metadata.owner == owner
        return knowsFileLength && session.metadata.sentOffset >= session.fileLength
    }

    /// The next request of `sessionId`'s events, oldest first: whole events only, at most
    /// `maxEvents` of them and `maxBytes` in all. The file comes first, then what is held in
    /// memory. nil when nothing is left, in which case the session's files are deleted, or when
    /// the file cannot be read right now, in which case they are kept.
    func nextChunk(of sessionId: String, maxEvents: Int, maxBytes: Int) -> Chunk? {
        // Lines are taken under the lock and decoded after it, so `hold` on the export path does
        // not wait on JSON parsing.
        guard let raw = nextLines(of: sessionId, maxEvents: maxEvents, maxBytes: maxBytes) else { return nil }
        return Chunk(sessionId: sessionId, events: raw.lines.compactMap(Self.decode),
                     fileEndOffset: raw.fileEndOffset, memoryCount: raw.memoryCount)
    }

    private func nextLines(of sessionId: String, maxEvents: Int, maxBytes: Int)
        -> (lines: [Data], fileEndOffset: UInt64?, memoryCount: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[sessionId] else { return nil }
        let file: (lines: [Data], endOffset: UInt64)?
        do {
            file = try fileLinesLocked(session, maxEvents: maxEvents, maxBytes: maxBytes)
        } catch {
            Log.e("[BackupStore] the held events of session \(sessionId) could not be read (\(error)) — kept for a later attempt")
            return nil
        }
        if let file {
            return (file.lines, file.endOffset, 0)
        }
        var taken = 0
        var bytes = 0
        for line in session.memory {
            guard taken < maxEvents, bytes + line.count <= maxBytes else { break }
            bytes += line.count
            taken += 1
        }
        guard taken > 0 else {
            removeLocked(sessionId)
            return nil
        }
        return (Array(session.memory.prefix(taken)), nil, taken)
    }

    /// A missing or short file is a normal case (the OS may purge the folder): what is there goes.
    /// A file that is there but cannot be read now throws: it is not taken for a deleted one.
    private func fileLinesLocked(_ session: Session, maxEvents: Int, maxBytes: Int) throws -> (lines: [Data], endOffset: UInt64)? {
        let fileURL = eventsURL(of: session.metadata.sessionId)
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            throw error
        }
        guard let start = Int(exactly: session.metadata.sentOffset), start < data.count else { return nil }
        let window = data[start..<min(data.count, start + maxBytes + 1)]
        var lines: [Data] = []
        var consumed = 0
        var lineStart = window.startIndex
        while lines.count < maxEvents, let newline = window[lineStart...].firstIndex(of: 0x0A) {
            let line = window[lineStart..<newline]
            guard consumed + line.count <= maxBytes || consumed == 0 else { break }
            consumed += line.count + 1
            lines.append(Data(line))
            lineStart = window.index(after: newline)
        }
        guard consumed > 0 else { return nil }
        return (lines, session.metadata.sentOffset + UInt64(consumed))
    }

    /// The chunk was delivered or refused for good: it is never sent again. A file fully sent
    /// whose cursor could not be saved is deleted now: left for the next request, an
    /// offline spell, a suspension or a kill before it would leave a restart the older cursor,
    /// sending the last chunk again.
    func commit(_ chunk: Chunk) {
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[chunk.sessionId] else { return }
        if let end = chunk.fileEndOffset {
            session.metadata.sentOffset = end
            saveMetadataLocked(&session)
            if session.metadataUnsaved && isFileSentLocked(session) {
                guard !session.memory.isEmpty else {
                    removeLocked(chunk.sessionId)
                    return
                }
                deleteFilesLocked(chunk.sessionId)
            }
        } else {
            let removed = session.memory.prefix(chunk.memoryCount)
            session.memoryBytes -= removed.reduce(0) { $0 + $1.count }
            session.memory.removeFirst(min(chunk.memoryCount, session.memory.count))
        }
        sessions[chunk.sessionId] = session
    }

    /// Counts one failed request of `sessionId` toward its limit.
    func countFailedUpload(of sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[sessionId] else { return }
        session.metadata.failedUploads += 1
        saveMetadataLocked(&session)
        sessions[sessionId] = session
    }

    // MARK: - Earlier launches

    /// Takes over what earlier launches (or SDK instances) left. `select` is handed every leftover
    /// that no other store of this process has, is readable and has not expired, and returns the
    /// ones to keep, having deleted the rest with the `...Locked` functions. Returns the kept ones.
    func adoptLeftovers(at now: Date, select: ([Metadata]) -> [Metadata]) -> [Metadata] {
        lock.lock()
        defer { lock.unlock() }
        // Held throughout, so of two instances adopting at once only one reads, trims and claims
        // a session: the other sees it claimed, and deletes none of its files.
        Ownership.lock.lock()
        defer { Ownership.lock.unlock() }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let adopted = select(readLeftoversLocked(in: files, at: now))
        for metadata in adopted {
            sessions[metadata.sessionId] = Session(metadata: metadata, saved: metadata)
            Ownership.adopted[metadata.sessionId] = owner
        }
        // Events files whose metadata is gone can never be attributed.
        for url in files where url.pathExtension == Self.eventsExtension {
            let id = url.deletingPathExtension().lastPathComponent
            if sessions[id] == nil && !FileManager.default.fileExists(atPath: metadataURL(of: id).path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return adopted
    }

    private func readLeftoversLocked(in files: [URL], at now: Date) -> [Metadata] {
        var leftovers: [Metadata] = []
        for url in files where url.lastPathComponent.hasSuffix(Self.metadataSuffix) {
            guard let data = try? Data(contentsOf: url) else { continue }
            guard let metadata = try? JSONDecoder().decode(Metadata.self, from: data) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            guard metadata.owner != owner, sessions[metadata.sessionId] == nil, !isOwnedElsewhereLocked(metadata) else { continue }
            // An offset no file can have is a corrupt session.
            guard Int(exactly: metadata.sentOffset) != nil, !metadata.isExpired(at: now) else {
                deleteFilesLocked(metadata.sessionId)
                continue
            }
            leftovers.append(metadata)
        }
        return leftovers
    }

    /// What is still to send of a leftover: a mostly delivered file has little left.
    func unsentBytesLocked(_ metadata: Metadata) -> Int {
        let fileBytes = existingFileLength(eventsURL(of: metadata.sessionId)).flatMap { Int(exactly: $0) } ?? 0
        return max(0, fileBytes - (Int(exactly: metadata.sentOffset) ?? fileBytes))
    }

    func hasEventsFileLocked(_ sessionId: String) -> Bool {
        FileManager.default.fileExists(atPath: eventsURL(of: sessionId).path)
    }

    // MARK: - Files

    func deleteFilesLocked(_ sessionId: String) {
        deleteEventsFileLocked(sessionId)
        try? FileManager.default.removeItem(at: metadataURL(of: sessionId))
    }

    func deleteEventsFileLocked(_ sessionId: String) {
        try? FileManager.default.removeItem(at: eventsURL(of: sessionId))
    }

    func writeMetadataLocked(_ metadata: Metadata) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writer.replace(metadataURL(of: metadata.sessionId), with: JSONEncoder().encode(metadata))
    }

    /// nil when there is no file.
    private func existingFileLength(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.uint64Value
    }

    private static func decode(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    private func eventsURL(of sessionId: String) -> URL {
        directory.appendingPathComponent(Self.fileName(sessionId)).appendingPathExtension(Self.eventsExtension)
    }

    private func metadataURL(of sessionId: String) -> URL {
        directory.appendingPathComponent(Self.fileName(sessionId) + Self.metadataSuffix)
    }

    /// Session ids are UUIDs the SDK mints; anything else is kept to a safe file name.
    private static func fileName(_ sessionId: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return String(sessionId.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }
}
