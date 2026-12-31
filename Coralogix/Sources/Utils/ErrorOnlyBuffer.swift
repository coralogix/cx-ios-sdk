//
//  ErrorOnlyBuffer.swift
//  Coralogix
//

import Foundation
import CoralogixInternal

/// Holds the events of sessions held until an error (`SessionMode.errorOnly`) until the error
/// happens in them, and decides what is kept of what earlier launches left.
///
/// This class only decides: what a session holds, and when its error makes that due. Storing the
/// events is `BackupStore`'s, on disk so that a crash, sent on the next launch, still finds the
/// events that came before it; sending them is `BackupManager`'s.
///
/// Passing any cap before an error clears the session's buffer and it starts again: what it keeps
/// is always its most recent stretch, never one cut off in the middle. The caps are smaller once
/// a write failed and the rest of the session is held in memory.
///
/// Thread safety: the state here changes together with the store's, so both are guarded by the
/// store's lock.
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

    let maxEvents: Int
    let maxBytes: Int
    let maxLeftoverBytes: Int
    let store: BackupStore
    /// The store's.
    private let lock: NSLock
    /// Oldest first, capped at `triggeredSessionsKept`.
    private var triggeredSessionIds: [String] = []
    /// Oldest first, capped at `discardedSessionsKept`.
    private var discardedSessionIds: [String] = []
    /// Ended sessions still within `endedSessionGrace`, with the timer that ends it.
    private var endingSessions: [String: DeliveryTimer] = [:]
    private let clock: DeliveryClock

    init(maxRumEvents: Int,
         store: BackupStore,
         clock: DeliveryClock = ErrorOnlyBuffer.defaultClock,
         maxLeftoverBytes: Int = ErrorOnlyBuffer.defaultMaxLeftoverBytes) {
        self.maxEvents = maxRumEvents
        self.maxBytes = min(maxRumEvents * Self.bytesPerEvent, Self.maxSessionBytes)
        self.maxLeftoverBytes = maxLeftoverBytes
        self.store = store
        self.lock = store.lock
        self.clock = clock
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
        var session = store.sessionLocked(sessionId) ?? store.newSessionLocked(sessionId)
        store.appendLocked(event, to: &session)

        let overflowed = session.eventCount > maxEvents
            || session.byteCount > maxBytes
            || session.memory.count > Self.maxMemoryEvents
            || session.memoryBytes > Self.maxMemoryBytes
        guard !overflowed else {
            Log.d("[ErrorOnlyBuffer] session \(sessionId) held more than its cap before an error — cleared")
            store.removeLocked(sessionId)
            return true
        }
        store.updateLocked(session)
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
        var session = store.sessionLocked(sessionId) ?? store.newSessionLocked(sessionId)
        store.appendLocked(event, to: &session)
        store.updateLocked(session)
        return .held
    }

    // MARK: - Trigger

    /// Whether `sessionId` had its error: in this process, or recorded by the launch that left its buffer.
    func isTriggered(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isTriggeredLocked(sessionId)
    }

    private func isTriggeredLocked(_ sessionId: String) -> Bool {
        triggeredSessionIds.contains(sessionId) || store.sessionLocked(sessionId)?.metadata.triggered == true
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
        let held = appendTriggerLocked(error, sessionId: sessionId, isAwaited: isAwaited)
        triggerLocked(sessionId)
        guard held, var session = store.sessionLocked(sessionId) else { return false }
        guard session.metadataUnsaved else { return true }
        // On disk the session still reads as one without an error, so a restart would delete the
        // error with it: the error is taken back out and sent live.
        store.removeLastFromDiskLocked(error, of: &session)
        session.metadata.holdsDeliveredError = nil
        store.updateLocked(session)
        return false
    }

    /// Appends the error that triggers `sessionId` to its events file. Past the caps on purpose:
    /// it is what the session waited for, and the session drains next.
    private func appendTriggerLocked(_ error: Data, sessionId: String, isAwaited: Bool) -> Bool {
        guard error.count <= Self.maxEventBytes, !discardedSessionIds.contains(sessionId) else { return false }
        let existing = store.sessionLocked(sessionId)
        var session = existing ?? store.newSessionLocked(sessionId)
        // Behind what is held in memory, or in a file an earlier launch left, it would not be last.
        guard !session.diskFailed, session.metadata.owner == store.owner else { return false }
        guard store.appendToDiskLocked(error, to: &session) else {
            if existing != nil {
                session.diskFailed = true
                store.updateLocked(session)
            }
            return false
        }
        // Set before `triggerLocked` saves the metadata, so the trigger and the mark reach disk together.
        session.metadata.holdsDeliveredError = isAwaited
        store.updateLocked(session)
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
        guard var session = store.sessionLocked(sessionId) else { return false }
        session.metadata.triggered = true
        // Persisted so a drain cut short resumes on the next launch instead of being taken for a
        // session that ended without an error.
        store.saveMetadataLocked(&session)
        store.updateLocked(session)
        return true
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
        store.removeLocked(sessionId)
    }

    /// Deletes every session this instance itself held that has not had its error. A buffer an
    /// earlier launch left for its crash stays: the crash, sent later, is its trigger.
    func discardAllUntriggered() {
        lock.lock()
        defer { lock.unlock() }
        for session in store.sessionsLocked() where !session.metadata.triggered && session.metadata.owner == store.owner {
            store.removeLocked(session.metadata.sessionId)
        }
        endingSessions.values.forEach { $0.cancel() }
        endingSessions = [:]
    }

    /// Sessions with a triggered buffer still to send.
    func triggeredSessions() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return store.sessionsLocked().filter(\.metadata.triggered).sorted { $0.metadata.createdAt < $1.metadata.createdAt }
            .map(\.metadata.sessionId)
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
        store.adoptLeftovers(at: clock.now()) { selectLeftoversLocked($0, crashedSessionIds: crashedSessionIds) }
            .filter(\.triggered).sorted { $0.createdAt < $1.createdAt }.map(\.sessionId)
    }

    /// The `leftovers` to keep; deletes the files of the rest.
    private func selectLeftoversLocked(_ leftovers: [BackupStore.Metadata],
                                       crashedSessionIds: Set<String>?) -> [BackupStore.Metadata] {
        let crashToCome = { (sessionId: String) in crashedSessionIds?.contains(sessionId) ?? true }
        var candidates: [BackupStore.Metadata] = []
        for metadata in leftovers {
            let waitsForCrash = crashToCome(metadata.sessionId)
            // A session that had its error and waits on its crash is kept even with nothing left to
            // send: it is the mark that sends that crash with hasError. With no crash to come, one
            // that sent everything is done with.
            let hasWork = metadata.triggered
                ? waitsForCrash || store.unsentBytesLocked(metadata) > 0
                : waitsForCrash && store.hasEventsFileLocked(metadata.sessionId)
            guard hasWork else {
                store.deleteFilesLocked(metadata.sessionId)
                continue
            }
            candidates.append(metadata)
        }
        var keptPerKind: [Bool: Int] = [:]
        var withinCount: [BackupStore.Metadata] = []
        for metadata in candidates.sorted(by: { $0.createdAt > $1.createdAt }) {
            if metadata.triggered && !crashToCome(metadata.sessionId) {
                let holdsDeliveredError = metadata.holdsDeliveredError == true
                keptPerKind[holdsDeliveredError, default: 0] += 1
                guard keptPerKind[holdsDeliveredError, default: 0] <= Self.maxLeftoverSessions else {
                    Log.e("[ErrorOnlyBuffer] the held events of session \(metadata.sessionId) are past the \(Self.maxLeftoverSessions) sessions kept to send — deleted")
                    store.deleteFilesLocked(metadata.sessionId)
                    continue
                }
            }
            withinCount.append(metadata)
        }
        return keepWithinLeftoverBudgetLocked(withinCount, crashedSessionIds: crashedSessionIds)
    }

    /// Keeps `leftovers` within `maxLeftoverBytes` of what they still have to send, deleting whole
    /// sessions, those whose loss costs least first and the oldest first within each. One with
    /// nothing left to send is skipped: deleting it frees nothing. Returns what is kept, a session
    /// that had its error and whose crash is still to come reduced to the mark that it had it.
    private func keepWithinLeftoverBudgetLocked(_ leftovers: [BackupStore.Metadata],
                                                crashedSessionIds: Set<String>?) -> [BackupStore.Metadata] {
        let sized = leftovers.map { (metadata: $0, bytes: store.unsentBytesLocked($0)) }
        var total = sized.reduce(0) { $0 + $1.bytes }
        guard total > maxLeftoverBytes else { return leftovers }
        // Expired leftovers never get here: they were deleted on reading. With the crashed sessions
        // unknown, an untriggered session goes first: it is sent only if a crash turns up for it,
        // which seldom happens. Then a triggered session's events alone; then a session whose crash
        // is known to be coming, which then arrives without what came before it; last, an ANR's
        // only copy, which nothing else would ever send. A triggered session is not ranked
        // as crash-pending on a guess, or it would outlast an older triggered one whose events are
        // as certain to be sent.
        func cost(_ metadata: BackupStore.Metadata) -> Int {
            if metadata.holdsDeliveredError == true { return 4 }
            if crashedSessionIds?.contains(metadata.sessionId) == true { return 3 }
            return metadata.triggered ? 2 : 1
        }
        let order = sized.sorted { (cost($0.metadata), $0.metadata.createdAt) < (cost($1.metadata), $1.metadata.createdAt) }
        var deleted: Set<String> = []
        var marks: [String: BackupStore.Metadata] = [:]
        for leftover in order where total > maxLeftoverBytes && leftover.bytes > 0 {
            let metadata = leftover.metadata
            Log.e("[ErrorOnlyBuffer] the held events of session \(metadata.sessionId) are past the \(maxLeftoverBytes) bytes earlier launches may keep — deleted")
            total -= leftover.bytes
            guard metadata.triggered, crashedSessionIds?.contains(metadata.sessionId) ?? true else {
                store.deleteFilesLocked(metadata.sessionId)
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
    private func reduceToTriggeredMarkLocked(_ metadata: BackupStore.Metadata) -> BackupStore.Metadata {
        store.deleteEventsFileLocked(metadata.sessionId)
        let mark = BackupStore.Metadata(sessionId: metadata.sessionId, owner: metadata.owner, createdAt: metadata.createdAt,
                                        triggered: true, sentOffset: 0, failedUploads: 0)
        do {
            try store.writeMetadataLocked(mark)
        } catch {
            Log.e("[ErrorOnlyBuffer] could not save that session \(metadata.sessionId) had its error (\(error)) — its earlier record is kept")
        }
        return mark
    }
}
