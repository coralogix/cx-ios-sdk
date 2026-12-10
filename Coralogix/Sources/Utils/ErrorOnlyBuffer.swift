//
//  ErrorOnlyBuffer.swift
//  Coralogix
//

import Foundation
import CoralogixInternal

/// Appends bytes to a file, cuts a file back to a length, and replaces a whole file. A protocol
/// so tests can make a write fail the way a full disk does.
protocol ErrorOnlyFileWriting {
    func append(_ data: Data, to url: URL) throws
    func truncate(_ url: URL, to length: UInt64)
    func replace(_ url: URL, with data: Data) throws
}

/// POSIX calls, because `FileHandle.write(_:)` raises an Objective-C exception on a full disk and
/// its throwing replacement needs iOS 13.4.
struct PosixFileWriter: ErrorOnlyFileWriting {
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

/// The events of sessions held until an error (`SessionMode.errorOnly`), one session per pair of
/// files: `<session>.jsonl`, one final encoded event per line, and `<session>.meta.json`, whether
/// the session has had its error and how far its delivery got.
///
/// Holds final events — after URL masking and every `beforeSend` — so draining never needs the
/// customer's callbacks again. Disk is the buffer so that a crash, sent on the next launch, still
/// finds the events that came before it; memory stays flat however many events a session holds.
///
/// Best effort: a write that fails is cut back to the last whole event and the rest of the session
/// is held in memory, within smaller caps. Passing any cap before an error clears the session's
/// buffer and it starts again: what it keeps is always its most recent stretch, never one cut off
/// in the middle.
final class ErrorOnlyBuffer {
    static let maxEventBytes = 1_024 * 1_024
    /// A session's byte cap is this per event of `maxRumEvents`, up to `maxSessionBytes`: several
    /// times an ordinary event, so with ordinary events `maxRumEvents` is reached first. Per
    /// session only: a session is never cleared for what other sessions hold.
    static let bytesPerEvent = 16 * 1_024
    static let maxSessionBytes = 100 * 1_024 * 1_024
    /// Earlier launches' sessions that had their error, kept at launch to send: the newest, as
    /// many as stored crashes of a kind. An offline device leaves one per launch with an error.
    static let maxLeftoverSessions = CrashDeliveryStore.maxPerKind
    /// What earlier launches' sessions may keep on disk together, counting what is still to send.
    /// Within the count bound, and with sessions waiting on their crash not counted by it, an
    /// offline device could otherwise keep over a gigabyte. This launch's sessions are left out:
    /// the live session is never cleared for what earlier launches left.
    static let maxLeftoverBytes = 100 * 1_024 * 1_024
    static let maxMemoryEvents = 1_000
    static let maxMemoryBytes = 4 * 1_024 * 1_024
    /// Sessions that had their error, remembered so their later events are sent as they happen;
    /// and sessions whose buffer was discarded at rotation, so a late event cannot start it again.
    static let triggeredSessionsKept = 32
    static let discardedSessionsKept = 32
    /// How long an ended session that had no error keeps its buffer: an error
    /// reported just before the session changed can still be in the batch processor or on a
    /// hybrid `beforeSend` round trip, and must still trigger it.
    static let endedSessionGrace: TimeInterval = 30

    private static let eventsExtension = "jsonl"
    private static let metadataSuffix = ".meta.json"
    private static let newline = Data([0x0A])

    struct Metadata: Codable, Equatable {
        let sessionId: String
        /// The buffer instance that wrote it: another one's file is a leftover of an earlier launch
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

    private struct Session {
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
        /// Set once a write failed: the rest of the session is held in memory.
        var diskFailed = false
        var memory: [Data] = []
        var memoryBytes = 0
    }

    #if DEBUG
    /// Tests only: where an SDK instance keeps its buffers instead of the app's folder, and the
    /// clock its grace periods run on. Not compiled in Release. Locked: a test sets them while an
    /// SDK instance from an earlier test may still be building a buffer on another thread.
    private static let testHooksLock = NSLock()
    private static var _testDirectory: URL?
    private static var _testClock: DeliveryClock?
    private static var _testMaxLeftoverBytes: Int?

    static var testDirectory: URL? {
        get { testHooksLock.lock(); defer { testHooksLock.unlock() }; return _testDirectory }
        set { testHooksLock.lock(); defer { testHooksLock.unlock() }; _testDirectory = newValue }
    }

    static var testClock: DeliveryClock? {
        get { testHooksLock.lock(); defer { testHooksLock.unlock() }; return _testClock }
        set { testHooksLock.lock(); defer { testHooksLock.unlock() }; _testClock = newValue }
    }

    /// Tests only: the budget of earlier launches' sessions, so a test needs no 100 MB of files.
    static var testMaxLeftoverBytes: Int? {
        get { testHooksLock.lock(); defer { testHooksLock.unlock() }; return _testMaxLeftoverBytes }
        set { testHooksLock.lock(); defer { testHooksLock.unlock() }; _testMaxLeftoverBytes = newValue }
    }
    #endif

    static var defaultMaxLeftoverBytes: Int {
        #if DEBUG
        if let testMaxLeftoverBytes { return testMaxLeftoverBytes }
        #endif
        return maxLeftoverBytes
    }

    static var defaultClock: DeliveryClock {
        #if DEBUG
        if let testClock { return testClock }
        #endif
        return SystemDeliveryClock()
    }

    static var defaultDirectory: URL {
        #if DEBUG
        if let testDirectory { return testDirectory }
        #endif
        return CrashDeliveryStore.defaultFolder.appendingPathComponent("error-only", isDirectory: true)
    }

    let directory: URL
    let maxEvents: Int
    let maxBytes: Int
    let maxLeftoverBytes: Int
    let owner = UUID().uuidString.lowercased()
    private let writer: ErrorOnlyFileWriting
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    /// Oldest first, capped at `triggeredSessionsKept`.
    private var triggeredSessionIds: [String] = []
    /// Oldest first, capped at `discardedSessionsKept`.
    private var discardedSessionIds: [String] = []
    /// Ended sessions still within `endedSessionGrace`, with the timer that ends it.
    private var endingSessions: [String: DeliveryTimer] = [:]
    private let clock: DeliveryClock

    init(maxRumEvents: Int,
         directory: URL = ErrorOnlyBuffer.defaultDirectory,
         writer: ErrorOnlyFileWriting = PosixFileWriter(),
         clock: DeliveryClock = ErrorOnlyBuffer.defaultClock,
         maxLeftoverBytes: Int = ErrorOnlyBuffer.defaultMaxLeftoverBytes) {
        self.directory = directory
        self.maxEvents = maxRumEvents
        self.maxBytes = min(maxRumEvents * Self.bytesPerEvent, Self.maxSessionBytes)
        self.maxLeftoverBytes = maxLeftoverBytes
        self.writer = writer
        self.clock = clock
        Ownership.lock.lock()
        Ownership.liveOwners.insert(owner)
        Ownership.lock.unlock()
    }

    deinit {
        relinquish()
    }

    // MARK: - Ownership

    /// Which buffers are in use in this process, and the leftovers each adopted, across SDK
    /// instances: an SDK initialized again without `shutdown()` leaves the earlier one running,
    /// and what it holds or adopted is not a leftover until it lets go.
    private enum Ownership {
        static let lock = NSLock()
        static var liveOwners: Set<String> = []
        /// Session id to the owner of the buffer that adopted it.
        static var adopted: [String: String] = [:]
    }

    /// This instance is done with its files: a later one may adopt what is left of them. Called
    /// once its drain has stopped, and when it is freed.
    func relinquish() {
        Ownership.lock.lock()
        defer { Ownership.lock.unlock() }
        Ownership.liveOwners.remove(owner)
        Ownership.adopted = Ownership.adopted.filter { $0.value != owner }
    }

    /// Whether another buffer of this process still has `metadata`'s session. Called with
    /// `Ownership.lock` held.
    private func isOwnedElsewhereLocked(_ metadata: Metadata) -> Bool {
        let holder = Ownership.adopted[metadata.sessionId]
        return (metadata.owner != owner && Ownership.liveOwners.contains(metadata.owner))
            || (holder != nil && holder != owner)
    }

    // MARK: - Holding

    /// Holds one final event of `sessionId`. Returns false, holding nothing, when the session has
    /// had its error in the meantime: the event is then sent as it happens.
    @discardableResult
    func hold(_ event: Data, sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isTriggeredLocked(sessionId) else { return false }
        guard !discardedSessionIds.contains(sessionId) else {
            Log.d("[ErrorOnlyBuffer] event of ended session \(sessionId) held for an error — dropped")
            return true
        }
        guard event.count <= Self.maxEventBytes else {
            Log.e("[ErrorOnlyBuffer] an event of \(event.count) bytes is over the 1 MB limit — dropped")
            return true
        }
        var session = sessions[sessionId] ?? newSession(sessionId)
        appendHeldLocked(event, to: &session)

        let overflowed = session.eventCount > maxEvents
            || session.byteCount > maxBytes
            || session.memory.count > Self.maxMemoryEvents
            || session.memoryBytes > Self.maxMemoryBytes
        guard !overflowed else {
            Log.d("[ErrorOnlyBuffer] session \(sessionId) held more than its cap before an error — cleared")
            removeLocked(sessionId)
            return true
        }
        sessions[sessionId] = session
        return true
    }

    /// What `holdStored` did with a stored crash.
    enum StoredHold: Equatable {
        /// Held: from now on the buffer's copy is the crash's only one.
        case held
        /// The session has had its error: the crash is sent as it is.
        case sessionHadItsError
        /// Too large to hold: dropped.
        case dropped
    }

    /// Holds a stored crash of `sessionId` that `beforeSend` left without error severity, so the
    /// session sends it if it has its error later. The crash's own file is deleted once it is
    /// held, so it is held past the caps, which would clear it with everything else, and for a
    /// session this buffer stopped holding for: it belongs to an earlier launch. It goes after
    /// what that launch left for the session, if anything.
    func holdStored(_ event: Data, sessionId: String) -> StoredHold {
        lock.lock()
        defer { lock.unlock() }
        guard !isTriggeredLocked(sessionId) else { return .sessionHadItsError }
        guard event.count <= Self.maxEventBytes else {
            Log.e("[ErrorOnlyBuffer] a stored crash of \(event.count) bytes is over the 1 MB limit — dropped")
            return .dropped
        }
        var session = sessions[sessionId] ?? newSession(sessionId)
        appendHeldLocked(event, to: &session)
        sessions[sessionId] = session
        return .held
    }

    private func newSession(_ sessionId: String) -> Session {
        Session(metadata: Metadata(sessionId: sessionId, owner: owner, createdAt: Date(), triggered: false,
                                   sentOffset: 0, failedUploads: 0))
    }

    /// Appends `event` to the session's file, or to its memory once a write has failed there.
    private func appendHeldLocked(_ event: Data, to session: inout Session) {
        if !session.diskFailed && !appendLocked(event, to: &session) {
            session.diskFailed = true
        }
        if session.diskFailed {
            session.memory.append(event)
            session.memoryBytes += event.count
        }
        session.eventCount += 1
        session.byteCount += event.count + 1
    }

    /// Returns whether the write reached disk. A failed one is cut back to the last whole event.
    private func appendLocked(_ event: Data, to session: inout Session) -> Bool {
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
            Log.e("[ErrorOnlyBuffer] could not write a held event (\(error)) — holding the rest of session \(session.metadata.sessionId) in memory")
            return false
        }
    }

    // MARK: - Trigger

    /// Whether `sessionId` had its error: in this process, or recorded by the launch that left its buffer.
    func isTriggered(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isTriggeredLocked(sessionId)
    }

    private func isTriggeredLocked(_ sessionId: String) -> Bool {
        triggeredSessionIds.contains(sessionId) || sessions[sessionId]?.metadata.triggered == true
    }

    /// Records that `sessionId` had its error. Returns whether it has held events to drain.
    @discardableResult
    func trigger(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return triggerLocked(sessionId)
    }

    /// Records that `sessionId` had its error, holding `error`, the event that is that error, as
    /// its last event: the error then goes out in the drain's requests, with what came before it,
    /// and is retried and kept across a restart like them. Returns false, holding nothing, when
    /// it could not be kept so: the caller sends it as it happens. The session has had its error
    /// either way. `isAwaited`: the error is an ANR whose waiter the caller answers as delivered
    /// once it is held, which makes the held file its only copy.
    func triggerHolding(_ error: Data, sessionId: String, isAwaited: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isTriggeredLocked(sessionId) else { return false }
        let held = appendTriggerLocked(error, sessionId: sessionId)
        // Set before `triggerLocked` saves the metadata, so the trigger and the mark reach disk together.
        if held { sessions[sessionId]?.metadata.holdsDeliveredError = isAwaited }
        triggerLocked(sessionId)
        guard held, var session = sessions[sessionId] else { return false }
        guard session.metadataUnsaved else { return true }
        // On disk the session still reads as one without an error, so a restart would delete the
        // error with it: the error is taken back out and sent live.
        let line = error.count + 1
        session.fileLength -= UInt64(line)
        writer.truncate(eventsURL(of: sessionId), to: session.fileLength)
        session.eventCount -= 1
        session.byteCount -= line
        session.metadata.holdsDeliveredError = nil
        sessions[sessionId] = session
        return false
    }

    /// Appends the error that triggers `sessionId` to its events file. Past the caps on purpose:
    /// it is what the session waited for, and the session drains next.
    private func appendTriggerLocked(_ error: Data, sessionId: String) -> Bool {
        guard error.count <= Self.maxEventBytes, !discardedSessionIds.contains(sessionId) else { return false }
        let existing = sessions[sessionId]
        var session = existing ?? newSession(sessionId)
        // Behind what is held in memory, or in a file an earlier launch left, it would not be last.
        guard !session.diskFailed, session.metadata.owner == owner else { return false }
        guard appendLocked(error, to: &session) else {
            if existing != nil {
                session.diskFailed = true
                sessions[sessionId] = session
            }
            return false
        }
        session.eventCount += 1
        session.byteCount += error.count + 1
        sessions[sessionId] = session
        return true
    }

    @discardableResult
    private func triggerLocked(_ sessionId: String) -> Bool {
        // A session in its grace that has its error is drained like any other.
        endingSessions.removeValue(forKey: sessionId)?.cancel()
        if !triggeredSessionIds.contains(sessionId) {
            triggeredSessionIds.append(sessionId)
            if triggeredSessionIds.count > Self.triggeredSessionsKept {
                triggeredSessionIds.removeFirst(triggeredSessionIds.count - Self.triggeredSessionsKept)
            }
        }
        guard var session = sessions[sessionId] else { return false }
        session.metadata.triggered = true
        // Persisted so a drain cut short resumes on the next launch instead of being taken for a
        // session that ended without an error.
        persistMetadataLocked(&session)
        sessions[sessionId] = session
        return true
    }

    /// Whether the drain may send `sessionId`'s next request, writing its metadata again first if
    /// the disk is behind. It may unless a restart could send a request delivered now a second
    /// time: the disk records the trigger but an older cursor, and the next request comes from
    /// the file. While the disk still reads as a session without an error, a restart deletes it,
    /// so a full disk does not stop the drain; nor does a failure count it could not save. Nor
    /// does a file fully sent: `commit` already deleted it, and what comes next is from memory.
    func maySend(of sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[sessionId], session.metadataUnsaved else { return true }
        persistMetadataLocked(&session)
        sessions[sessionId] = session
        guard session.metadataUnsaved, let saved = session.saved, saved.triggered else { return true }
        return saved.sentOffset == session.metadata.sentOffset || isFileSentLocked(session)
    }

    /// `fileLength` counts only what this instance appended: an adopted file's length is unknown.
    private func isFileSentLocked(_ session: Session) -> Bool {
        let knowsFileLength = session.diskFailed || session.metadata.owner == owner
        return knowsFileLength && session.metadata.sentOffset >= session.fileLength
    }

    /// Writes the metadata, trying once more on failure, and records whether it reached disk.
    private func persistMetadataLocked(_ session: inout Session) {
        let hasFile = session.fileCreated || session.metadata.owner != owner
        guard hasFile else { return }
        let saved = (try? writeMetadataLocked(session.metadata)) != nil
            || (try? writeMetadataLocked(session.metadata)) != nil
        if saved {
            session.saved = session.metadata
        } else {
            Log.e("[ErrorOnlyBuffer] could not save the state of session \(session.metadata.sessionId)")
        }
        session.metadataUnsaved = !saved
    }

    /// Called when `sessionId` ends. Unless it had its error, it keeps holding for
    /// `endedSessionGrace`: a late event of it is still held, and a late error still triggers it.
    /// When the grace runs out without one, its buffer is discarded.
    func endSession(_ sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !isTriggeredLocked(sessionId), endingSessions[sessionId] == nil,
              !discardedSessionIds.contains(sessionId) else { return }
        endingSessions[sessionId] = clock.schedule(at: clock.now().addingTimeInterval(Self.endedSessionGrace)) { [weak self] in
            self?.discardUntriggered(sessionId)
        }
    }

    /// Whether `sessionId` ended within `endedSessionGrace` and has not had its error yet.
    func isInGrace(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return endingSessions[sessionId] != nil
    }

    /// Deletes what `sessionId` held, unless it had its error, and never holds for it again: a
    /// later event of it is dropped rather than starting a new buffer.
    func discardUntriggered(_ sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        endingSessions.removeValue(forKey: sessionId)?.cancel()
        guard !isTriggeredLocked(sessionId) else { return }
        if !discardedSessionIds.contains(sessionId) {
            discardedSessionIds.append(sessionId)
            if discardedSessionIds.count > Self.discardedSessionsKept {
                discardedSessionIds.removeFirst(discardedSessionIds.count - Self.discardedSessionsKept)
            }
        }
        removeLocked(sessionId)
    }

    /// Deletes every session this instance itself held that has not had its error. A buffer an
    /// earlier launch left for its crash stays: the crash, sent later, is its trigger.
    func discardAllUntriggered() {
        lock.lock()
        defer { lock.unlock() }
        for (id, session) in sessions where !session.metadata.triggered && session.metadata.owner == owner {
            removeLocked(id)
        }
        endingSessions.values.forEach { $0.cancel() }
        endingSessions = [:]
    }

    // MARK: - Draining

    func metadata(of sessionId: String) -> Metadata? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[sessionId]?.metadata
    }

    /// Sessions with a triggered buffer still to send.
    func triggeredSessions() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.filter(\.metadata.triggered).sorted { $0.metadata.createdAt < $1.metadata.createdAt }
            .map(\.metadata.sessionId)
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
            Log.e("[ErrorOnlyBuffer] the held events of session \(sessionId) could not be read (\(error)) — kept for a later attempt")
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
    /// whose cursor could not be saved is deleted now: left for the drain's next request, an
    /// offline spell, a suspension or a kill before it would leave a restart the older cursor,
    /// sending the last chunk again.
    func commit(_ chunk: Chunk) {
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[chunk.sessionId] else { return }
        if let end = chunk.fileEndOffset {
            session.metadata.sentOffset = end
            persistMetadataLocked(&session)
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

    /// Counts one failed request of `sessionId`'s drain toward its limit.
    func countFailedUpload(of sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[sessionId] else { return }
        session.metadata.failedUploads += 1
        persistMetadataLocked(&session)
        sessions[sessionId] = session
    }

    func remove(_ sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        removeLocked(sessionId)
    }

    // MARK: - Earlier launches

    /// Adopts what earlier launches (or SDK instances) left. One that had its error is kept to
    /// send; one whose session has a crash still to report waits for that crash, its trigger; the
    /// rest is deleted. `crashedSessionIds` is nil until every crash earlier launches left is
    /// accounted for: then any session may have a crash to come, so none is deleted for lacking
    /// one or counted toward `maxLeftoverSessions`, and only `maxLeftoverBytes` bounds them. An
    /// expired leftover is deleted whatever its crash — a buffer waiting on a crash that is never
    /// sent would otherwise stay forever. Of the ones that had their error and wait on no crash,
    /// the newest `maxLeftoverSessions` are kept and the older deleted; one holding an ANR's only
    /// copy is counted only against others like it, as a stored ANR is against other ANRs. One whose crash is still to come is not counted: the
    /// crash would arrive without what its session held, and there are no more of those than
    /// stored crashes. Then, past `maxLeftoverBytes` together, whole sessions are deleted until the
    /// rest fit (`keepWithinLeftoverBudgetLocked`). Returns the kept ones that already had their
    /// error, oldest first, to drain now.
    func adoptLeftovers(crashedSessionIds: Set<String>?) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        // Held throughout, so of two instances adopting at once only one reads, trims and claims
        // a session: the other sees it claimed, and deletes none of its files.
        Ownership.lock.lock()
        defer { Ownership.lock.unlock() }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let now = clock.now()
        let crashToCome = { (sessionId: String) in crashedSessionIds?.contains(sessionId) ?? true }
        var candidates: [Metadata] = []
        for url in files where url.lastPathComponent.hasSuffix(Self.metadataSuffix) {
            guard let data = try? Data(contentsOf: url) else { continue }
            guard let metadata = try? JSONDecoder().decode(Metadata.self, from: data) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            guard metadata.owner != owner, sessions[metadata.sessionId] == nil, !isOwnedElsewhereLocked(metadata) else { continue }
            let waitsForCrash = crashToCome(metadata.sessionId)
            // A session that had its error and waits on its crash is kept even with nothing left to
            // send: it is the mark that sends that crash with hasError. With no crash to come, one
            // that sent everything is done with.
            let hasWork = metadata.triggered
                ? waitsForCrash || unsentBytesLocked(metadata) > 0
                : waitsForCrash && FileManager.default.fileExists(atPath: eventsURL(of: metadata.sessionId).path)
            // An offset no file can have is a corrupt buffer.
            guard Int(exactly: metadata.sentOffset) != nil, !metadata.isExpired(at: now), hasWork else {
                deleteFilesLocked(metadata.sessionId)
                continue
            }
            candidates.append(metadata)
        }
        var keptPerKind: [Bool: Int] = [:]
        var withinCount: [Metadata] = []
        for metadata in candidates.sorted(by: { $0.createdAt > $1.createdAt }) {
            if metadata.triggered && !crashToCome(metadata.sessionId) {
                let holdsDeliveredError = metadata.holdsDeliveredError == true
                keptPerKind[holdsDeliveredError, default: 0] += 1
                guard keptPerKind[holdsDeliveredError, default: 0] <= Self.maxLeftoverSessions else {
                    Log.e("[ErrorOnlyBuffer] the held events of session \(metadata.sessionId) are past the \(Self.maxLeftoverSessions) sessions kept to send — deleted")
                    deleteFilesLocked(metadata.sessionId)
                    continue
                }
            }
            withinCount.append(metadata)
        }
        let adopted = keepWithinLeftoverBudgetLocked(withinCount, crashedSessionIds: crashedSessionIds)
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
        return adopted.filter(\.triggered).sorted { $0.createdAt < $1.createdAt }.map(\.sessionId)
    }

    /// Keeps `leftovers` within `maxLeftoverBytes` of what they still have to send, deleting whole
    /// sessions, those whose loss costs least first and the oldest first within each. One with
    /// nothing left to send is skipped: deleting it frees nothing. Returns what is kept, a session
    /// that had its error and whose crash is still to come reduced to the mark that it had it.
    private func keepWithinLeftoverBudgetLocked(_ leftovers: [Metadata], crashedSessionIds: Set<String>?) -> [Metadata] {
        let sized = leftovers.map { (metadata: $0, bytes: unsentBytesLocked($0)) }
        var total = sized.reduce(0) { $0 + $1.bytes }
        guard total > maxLeftoverBytes else { return leftovers }
        // Expired leftovers never get here: they were deleted on reading. With the crashed sessions
        // unknown, an untriggered session goes first: it is sent only if a crash turns up for it,
        // which seldom happens. Then a triggered session's events alone; then a session whose crash
        // is known to be coming, which then arrives without what came before it; last, an ANR's
        // only copy, which nothing else would ever send. A triggered session is not ranked
        // as crash-pending on a guess, or it would outlast an older triggered one whose events are
        // as certain to be sent.
        func cost(_ metadata: Metadata) -> Int {
            if metadata.holdsDeliveredError == true { return 4 }
            if crashedSessionIds?.contains(metadata.sessionId) == true { return 3 }
            return metadata.triggered ? 2 : 1
        }
        let order = sized.sorted { (cost($0.metadata), $0.metadata.createdAt) < (cost($1.metadata), $1.metadata.createdAt) }
        var deleted: Set<String> = []
        var marks: [String: Metadata] = [:]
        for leftover in order where total > maxLeftoverBytes && leftover.bytes > 0 {
            let metadata = leftover.metadata
            Log.e("[ErrorOnlyBuffer] the held events of session \(metadata.sessionId) are past the \(maxLeftoverBytes) bytes earlier launches may keep — deleted")
            total -= leftover.bytes
            guard metadata.triggered, crashedSessionIds?.contains(metadata.sessionId) ?? true else {
                deleteFilesLocked(metadata.sessionId)
                deleted.insert(metadata.sessionId)
                continue
            }
            marks[metadata.sessionId] = reduceToTriggeredMarkLocked(metadata)
        }
        return leftovers.compactMap { deleted.contains($0.sessionId) ? nil : marks[$0.sessionId] ?? $0 }
    }

    /// Deletes the events of a session that had its error but keeps that mark, as a session that
    /// sent everything keeps it: its crash, still to come, then goes with hasError even when
    /// `beforeSend` lowered its severity. The events go first: a mark, whose offset is 0, written
    /// over a file still there would have the next launch send that file again from its start. A
    /// kill in between, or a mark that cannot be written, leaves the earlier metadata, which also
    /// records the trigger and serves as the mark.
    private func reduceToTriggeredMarkLocked(_ metadata: Metadata) -> Metadata {
        try? FileManager.default.removeItem(at: eventsURL(of: metadata.sessionId))
        let mark = Metadata(sessionId: metadata.sessionId, owner: metadata.owner, createdAt: metadata.createdAt,
                            triggered: true, sentOffset: 0, failedUploads: 0)
        do {
            try writeMetadataLocked(mark)
        } catch {
            Log.e("[ErrorOnlyBuffer] could not save that session \(metadata.sessionId) had its error (\(error)) — its earlier record is kept")
        }
        return mark
    }

    /// What the drain has yet to send: a mostly delivered file takes little of the budget.
    private func unsentBytesLocked(_ metadata: Metadata) -> Int {
        let fileBytes = existingFileLength(eventsURL(of: metadata.sessionId)).flatMap { Int(exactly: $0) } ?? 0
        return max(0, fileBytes - (Int(exactly: metadata.sentOffset) ?? fileBytes))
    }

    /// nil when there is no file.
    private func existingFileLength(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.uint64Value
    }

    // MARK: - Files

    private func removeLocked(_ sessionId: String) {
        sessions.removeValue(forKey: sessionId)
        deleteFilesLocked(sessionId)
        Ownership.lock.lock()
        if Ownership.adopted[sessionId] == owner { Ownership.adopted.removeValue(forKey: sessionId) }
        Ownership.lock.unlock()
    }

    private func deleteFilesLocked(_ sessionId: String) {
        try? FileManager.default.removeItem(at: eventsURL(of: sessionId))
        try? FileManager.default.removeItem(at: metadataURL(of: sessionId))
    }

    private func writeMetadataLocked(_ metadata: Metadata) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writer.replace(metadataURL(of: metadata.sessionId), with: JSONEncoder().encode(metadata))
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
