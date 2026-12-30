//
//  SessionManager.swift
//
//
//  Created by Coralogix DEV TEAM on 01/05/2024.
//

import Foundation
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif

#if canImport(UIKit)
import UIKit
#endif

/// One-shot token representing a pending snapshot promotion requested by
/// `setUserContext`. Its presence *is* the state: `SessionManager` holds at most one,
/// consuming it yields it exactly once, and `CxRum` carries the consumed token so the
/// `beforeSend` drop path can hand it back (re-arm) when the promoted span never ships.
struct PendingSnapshotTrigger {
    /// Session the promotion was requested in. Only spans of this session may carry
    /// the promotion, and a handed-back token re-arms only while this still matches
    /// the active session — a rotation invalidates it, so a delayed `beforeSend` drop
    /// can never promote an event in the fresh session for a prior session's
    /// user-context change.
    let sessionId: String?

    /// The user context captured at arm time. The promoted event's session context is
    /// overridden with this, because neither of its usual sources is guaranteed fresh:
    /// the carrier span's identity attributes were stamped at span creation, and the
    /// exporter options are a struct copied per span at encode — both can predate the
    /// `setUserContext` call that armed this token. nil records a cleared context:
    /// the promoted event reports the empty identity and omits `user_metadata`,
    /// exactly like every non-promoted event after the clear.
    let userContext: UserContext?

    /// When the token was armed. A span that started earlier describes a moment
    /// before the user change — promoting it would rewrite that moment's identity
    /// and contradict what `tracesExporter` already emitted for the same span.
    let armedAt: TimeInterval

    init(sessionId: String? = nil, userContext: UserContext? = nil, armedAt: TimeInterval = 0) {
        self.sessionId = sessionId
        self.userContext = userContext
        self.armedAt = armedAt
    }

    /// Whether a span may carry this promotion: it must belong to the session the
    /// token was armed in and have started at or after the arm. A nil start time is
    /// treated as eligible — losing the promotion over an unstampable span would
    /// drop it for nothing.
    func canPromote(sessionId: String, spanStartTime: TimeInterval?) -> Bool {
        guard self.sessionId == sessionId else { return false }
        guard let spanStartTime else { return true }
        return spanStartTime >= armedAt
    }
}

/**
 * When Is a New Session Created?
 *
 * A new session is created under the following circumstances:
 *
 * 1. **Idle Timeout**
 *    If the time since the last recorded activity exceeds the idle interval (15 minutes),
 *    the `setupSessionMetadata` method is called from `checkIdleTime`.
 *
 *    ```swift
 *    if timeSinceLastActivity > idleInterval {
 *        self.setupSessionMetadata()
 *        Log.d("Function has been idle for 15 minutes.")
 *    }
 *    ```
 *
 * 2. **An Hour Has Passed**
 *    The `getSessionMetadata` method checks if an hour has passed since the current session was created.
 *    If so, it triggers `setupSessionMetadata` to create a new session.
 *
 *    ```swift
 *    if let sessionCreationDate = self.sessionMetadata?.sessionCreationDate,
 *       self.hasAnHourPassed(since: sessionCreationDate) {
 *        self.setupSessionMetadata()
 *    }
 *    ```
 *
 * 3. **Explicit Session Management**
 *    The `setupSessionMetadata` method can also be invoked explicitly, such as during a reset or other custom logic.
 */

public class SessionManager {
    internal var sessionMetadata: SessionMetadata?
    private var prevSessionMetadata: SessionMetadata?
    /// The session every event of the live one names as its previous one. Guarded by `sessionLock`.
    private var prevSession: PrevSession?

    /// The last few sessions this process ended, oldest first, each with the stamp its spans last carried.
    /// A hybrid request is reported at completion, so one that started in an ended session is reported in it
    /// from here — even if more than one rotation happened while it was in flight.
    private var endedSessions: [SessionStamp] = []
    private static let endedSessionsKept = 8
    /// A session this old (seconds) rolls on the next activity; replay gets it in CurrentState.
    internal static let maxSessionAge: TimeInterval = 3600

    /// What a span made in one session records about it: identity, sampling decision, the session before
    /// it (`prev_*`) and the view. Taken under `sessionLock` in one step, so no part of it can come from
    /// another session.
    private struct SessionStamp {
        let sessionId: String
        let creationDate: TimeInterval
        let sampledIn: Bool
        let errorOnly: Bool
        let prevSession: PrevSession?
        /// nil when no view source was wired (`viewProvider`), so the span's own view is left in place.
        let view: (name: String?, number: Int?)?

        /// A nil value removes the attribute: the span is made later, possibly in the next session, and
        /// must keep none of that session's breadcrumbs or view number.
        var spanAttributes: [(key: String, value: AttributeValue?)] {
            var attributes: [(key: String, value: AttributeValue?)] = [
                (Keys.sessionId.rawValue, .string(sessionId)),
                (Keys.sessionCreationDate.rawValue, .string(String(Int(creationDate)))),
                (Keys.spanSessionSampledIn.rawValue, .string(String(sampledIn))),
                (Keys.spanSessionOnlyWithErrorMode.rawValue, .string(String(errorOnly)))
            ]
            attributes += PrevSession.spanAttributes(of: prevSession).map { ($0.key, $0.value.map(AttributeValue.string)) }
            if let view {
                attributes.append((Keys.spanViewName.rawValue, .string(view.name ?? Keys.undefined.rawValue)))
                attributes.append((Keys.spanViewNumber.rawValue, view.number.map(AttributeValue.int)))
            }
            return attributes
        }
    }

    /// The live view's name and number, read under `sessionLock` into every `SessionStamp` so the view
    /// belongs to the stamped session — view numbers restart with each session. Set by the exporter, which
    /// owns the `ViewManager`; that queue never calls back into this class, so the read cannot deadlock.
    var viewProvider: (() -> (name: String?, number: Int?))?
    /// The session that was live when the previous launch ended, captured once at init.
    ///
    /// `sessionMetadata.old*` cannot serve: it is re-read from the keychain on every rotation, and by
    /// then the keychain holds this launch's sessions. Guarded by `sessionLock`; written only at init
    /// and by tests.
    private var _lastLaunchSession: LastLaunchSession?
    /// Counters of sessions that are no longer live — see `SessionSnapshotStore`.
    internal let snapshotStore: SessionSnapshotStore

    internal var lastActivity = Date()
    /// When the user was last active. Unlike `lastActivity`, a session that starts without the user, as from
    /// an event in the background, does not move it. Guarded by `sessionLock`.
    internal var userLastSeen = Date()
    private let idleInterval: TimeInterval = 15 * 60  // 15 minutes in seconds
    private var errorCount: Int = 0
    private var clickCount: Int = 0
    private let countersLock = NSLock()
    /// Serializes session-rotation read/write. Network instrumentation reads
    /// run on URLSession delegate threads, so concurrent reads on stale sessions
    /// need to serialize to avoid two rotations producing two different new
    /// session IDs. Kept as `NSRecursiveLock` defensively — callers must drop
    /// the lock before invoking callbacks (see `setupSessionMetadata`), so no
    /// recursion is intended on this path, but recursion-safe semantics protect
    /// against future regressions.
    private let sessionLock = NSRecursiveLock()
    public var sessionEndedCallback: (() -> Void)?
    /// Fired on every session rotation. Internal-only — host apps have no use for setting this.
    /// Receives the new session id and **that rotation's own** sampling decision. The decision is
    /// passed rather than re-read: reading `isSessionSampledIn` when the callback runs would pick up
    /// whatever the latest rotation left behind, so a concurrent rotation could make a sampled-in
    /// transition invisible to the callback that was supposed to act on it.
    internal var samplingReevaluationCallback: ((String, Bool) -> Void)?
    /// Told the id of the session a rotation ended, *under* `sessionLock`, in the same step that
    /// stops it being live: no reader can see the old session as neither live nor ended. Like the
    /// crash-stamp observer it must stay cheap, never block, and never call back into this class.
    internal var endedSessionIdCallback: ((String) -> Void)?

    /// Rolls the sampling decision for a newly rotated session. Installed once at startup;
    /// invoked inside `performRotationLocked` so the decision is replaced atomically with
    /// the session identity — the single roll per rotation is what both the exporter's
    /// sampling filter and the per-span stamp observe, so they can never disagree.
    internal var samplingRoller: (() -> Bool)?
    private var _isSessionSampledIn: Bool = true
    /// Whether the live session is held until an error. Derived from the sampling decision by
    /// `errorOnlyPolicy` every time that decision is made, under the same lock, so the two always
    /// describe one session.
    private var _isSessionErrorOnly: Bool = false
    private var _errorOnlyPolicy: ((Bool) -> Bool)?

    /// Identity of the live session, in the form crash context records it.
    struct CrashStamp: Equatable {
        let sessionId: String
        let creationDate: TimeInterval
        let sampledIn: Bool
        var errorOnly: Bool = false
        var prevSession: PrevSession? = nil
    }

    /// Told the live session's identity on every rotation and sampling decision, *under*
    /// `sessionLock`, so a crash can never be written with an identity that is already gone. The
    /// one exception to running callbacks outside the lock: it must stay cheap and never block.
    /// Guarded by `sessionLock`; passed to `init` so it sees the first session too.
    private var _crashStampObserver: ((CrashStamp) -> Void)?

    /// Detaches the observer, so a manager the SDK has shut down — whose foreground and tap
    /// observers keep rotating sessions — cannot write its sessions over a newer instance's.
    func detachCrashStampObserver() {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        _crashStampObserver = nil
    }

    /// Attaches `observer` when none is attached and tells it the live session at once. For a
    /// manager not built by `forLaunch()` — one a host app passes in — so its sessions still
    /// reach the crash context.
    func attachCrashStampObserverIfNeeded(_ observer: @escaping (CrashStamp) -> Void) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard _crashStampObserver == nil else { return }
        _crashStampObserver = observer
        notifyCrashStampLocked()
    }

    /// The seed the first session adopts instead of minting its own id. Consumed by that rotation.
    private var pendingLaunchSessionId: String?

    /// Whether the current session was sampled in. Per-session: re-rolled on every
    /// rotation. Defaults to `true` until the SDK seeds it (sessions created before the
    /// roller is installed inherit the init-time roll via `setSessionSampledIn`).
    internal var isSessionSampledIn: Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _isSessionSampledIn
    }

    /// Whether the current session is held until an error (`SessionMode.errorOnly`).
    internal var isSessionErrorOnly: Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _isSessionErrorOnly
    }

    /// Installs the rule that turns a session's sampling decision into whether it is held until an
    /// error. Set at startup before the decision is seeded; nil holds no session.
    internal func setErrorOnlyPolicy(_ policy: ((Bool) -> Bool)?) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        _errorOnlyPolicy = policy
    }

    /// Seeds the decision for the session that already exists when the SDK starts up
    /// (created by `init` before `samplingRoller` could be installed).
    internal func setSessionSampledIn(_ sampledIn: Bool) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        applySamplingLocked(sampledIn)
        persistSessionSamplingLocked()
        notifyCrashStampLocked()
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func applySamplingLocked(_ sampledIn: Bool) {
        _isSessionSampledIn = sampledIn
        _isSessionErrorOnly = _errorOnlyPolicy?(sampledIn) ?? false
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func crashStampLocked() -> CrashStamp? {
        guard let current = sessionMetadata, !current.sessionId.isEmpty else { return nil }
        return CrashStamp(sessionId: current.sessionId,
                          creationDate: current.sessionCreationDate,
                          sampledIn: _isSessionSampledIn,
                          errorOnly: _isSessionErrorOnly,
                          prevSession: prevSession)
    }

    /// The crash stamp as last published, readable without `sessionLock`. The hang watchdog reads
    /// this: a thread stalled in keychain or crash-context I/O while holding `sessionLock` is
    /// exactly the hang it must record, so it cannot wait on that lock to learn the session.
    var lastPublishedCrashStamp: CrashStamp? {
        crashStampSnapshotLock.lock()
        defer { crashStampSnapshotLock.unlock() }
        return _crashStampSnapshot
    }

    /// A leaf lock: taken alone or inside `sessionLock`, never the other way round.
    private let crashStampSnapshotLock = NSLock()
    private var _crashStampSnapshot: CrashStamp?

    /// PRECONDITION: caller holds `sessionLock`.
    private func notifyCrashStampLocked() {
        guard let stamp = publishCrashStampSnapshotLocked(), let observer = _crashStampObserver else { return }
        observer(stamp)
    }

    /// PRECONDITION: caller holds `sessionLock`.
    @discardableResult
    private func publishCrashStampSnapshotLocked() -> CrashStamp? {
        let stamp = crashStampLocked()
        crashStampSnapshotLock.lock()
        _crashStampSnapshot = stamp
        crashStampSnapshotLock.unlock()
        return stamp
    }

    /// Mirrors the live decision into the keychain next to the session identity, so a
    /// crash captured on the next launch can be attributed with the crashed session's
    /// decision (`lastLaunchSession`, for a report that names no session) instead of the relaunch's fresh roll.
    /// PRECONDITION: caller holds `sessionLock` (same discipline as the identity writes
    /// in `SessionMetadata.loadPrevSession`, which also run under the lock).
    private func persistSessionSamplingLocked() {
        let keychain = KeychainManager()
        keychain.writeStringToKeychain(service: Keys.service.rawValue,
                                       key: Keys.keySessionSampledIn.rawValue,
                                       value: String(_isSessionSampledIn))
        keychain.writeStringToKeychain(service: Keys.service.rawValue,
                                       key: Keys.keySessionOnlyWithErrorMode.rawValue,
                                       value: String(_isSessionErrorOnly))
    }

    /// Guarded by `sessionLock`.
    private var _hasRecording = false
    var hasRecording: Bool {
        get {
            sessionLock.lock()
            defer { sessionLock.unlock() }
            return _hasRecording
        }
        set {
            sessionLock.lock()
            let changed = _hasRecording != newValue
            _hasRecording = newValue
            sessionLock.unlock()
            if changed { notifyCountersChanged() }
        }
    }

    /// Tests only: runs inside `markRecorded`'s locked step, between the live-session read and the set.
    internal var afterRecordedSessionRead: (() -> Void)?

    /// Whether the live session started while the user was away. Guarded by `sessionLock`.
    private var liveStartedWhileAway = false

    /// Of the sessions not sent as a whole (sampled out, held until an error, or started while the user
    /// was away): the last one that sent an event, and the one that ended having sent none so far,
    /// whose event can still be on the way. Guarded by `sessionLock`.
    private var sentSessionId: String?
    private var unsentEndedSession: PrevSession?

    /// An event of `sessionId` goes out. When that session has just ended, it is the previous
    /// session after all.
    func markSent(_ sessionId: String) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if sessionMetadata?.sessionId == sessionId {
            sentSessionId = sessionId
        } else if let ended = unsentEndedSession, ended.id == sessionId {
            prevSession = ended
            unsentEndedSession = nil
            notifyCrashStampLocked()
        }
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func liveSentSomethingLocked() -> Bool {
        let isSentAsAWhole = _isSessionSampledIn && !_isSessionErrorOnly && !liveStartedWhileAway
        return isSentAsAWhole || sentSessionId == sessionMetadata?.sessionId
    }

    /// Fired after any session counter changes, outside `countersLock`.
    private var _countersChanged: (() -> Void)?
    var countersChanged: (() -> Void)? {
        get {
            countersLock.lock()
            defer { countersLock.unlock() }
            return _countersChanged
        }
        set {
            countersLock.lock()
            defer { countersLock.unlock() }
            _countersChanged = newValue
        }
    }

    private func notifyCountersChanged() {
        countersChanged?()
    }

    public var lastSnapshotEventTime: Date?

    /// One-shot token armed by `setUserContext` so the next exported event is promoted
    /// to a snapshot event. Mirrors the browser SDK's `shouldTriggerSnapshotContext`:
    /// user data reaches the backend on events, and the backend refreshes session-level
    /// user info from snapshot events — promoting the next event is exactly sufficient,
    /// with no synthetic event type on the wire.
    private var _pendingSnapshotTrigger: PendingSnapshotTrigger?

    func triggerSnapshotOnNextEvent(userContext: UserContext? = nil) {
        // Two-phase like sessionSpanAttributes(): getSessionMetadata() first so a due
        // 1-hour rotation fires now and the token is stamped with the session the next
        // span will actually carry. A direct read would stamp the stale id — no future
        // span could ever match it, and the rotation would then discard the token
        // unconsumed (the 24h-session bug family).
        _ = getSessionMetadata()

        sessionLock.lock()
        defer { sessionLock.unlock() }
        _pendingSnapshotTrigger = PendingSnapshotTrigger(sessionId: sessionMetadata?.sessionId,
                                                         userContext: userContext,
                                                         armedAt: Date().timeIntervalSince1970)
    }

    /// One-shot: yields the token at most once per arm. Take-and-clear is atomic so
    /// concurrent span exports cannot both consume it.
    func consumePendingSnapshotTrigger() -> PendingSnapshotTrigger? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        let pending = _pendingSnapshotTrigger
        _pendingSnapshotTrigger = nil
        return pending
    }

    /// Hands a consumed token back when the promoted span never shipped (`beforeSend`
    /// dropped it, or `build()` rejected an ineligible carrier). The session check runs
    /// under the same lock that rotation holds while clearing the pending token, so a
    /// token from a rotated-out session can never re-arm a promotion in the fresh
    /// session; the rotation check fires first so that comparison is against a live
    /// session, not a stale one. The empty-slot guard keeps a stale hand-back from
    /// displacing a fresher arm: if `setUserContext` ran again while the dropped span
    /// was in flight, the slot already holds the newer context — overwriting it would
    /// promote the previous identity and lose the newer promotion entirely.
    func restorePendingSnapshotTrigger(_ token: PendingSnapshotTrigger) {
        _ = getSessionMetadata()

        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard token.sessionId == sessionMetadata?.sessionId,
              _pendingSnapshotTrigger == nil else { return }
        _pendingSnapshotTrigger = token
    }

    public var isIdle: Bool {
        let timeSinceLastActivity = Date().timeIntervalSince(self.lastActivity)
        return timeSinceLastActivity > idleInterval
    }

    /// What the RUM bus reports about the live session.
    struct BusSession: Equatable {
        let sessionId: String
        let creationDate: TimeInterval
        let kept: Bool
        let idle: Bool
    }

    /// Arms the one-shot idle check `delay` seconds ahead; `check` runs it. The default is a real timer
    /// that fires on its own, so an idle onset is reported without waiting for the next event.
    internal lazy var scheduleIdleCheck: (TimeInterval, @escaping () -> Void) -> Void = { [idleTimer = self.idleTimer] delay, check in
        idleTimer.arm(after: delay, check)
    }
    private let idleTimer = IdleTimer()
    /// Both guarded by `sessionLock`. Nil while no bus is attached.
    private var busChanged: ((BusSession) -> Void)?
    private var lastBusSession: BusSession?
    /// What the bus reports as idle: set by the idle check, cleared by every rotation, so a new session
    /// always starts not idle. Guarded by `sessionLock`.
    private var busIdle = false
    /// One idle check is armed at a time; a check from an earlier arm (or before `detachBus`) is stale.
    /// Both guarded by `sessionLock`.
    private var idleCheckArmed = false
    private var idleCheckGeneration = 0

    /// Starts reporting this manager's session changes to `changed`, and hands the session as it stands to
    /// `initial` first. Both run under `sessionLock`, so no change can come between them or out of order.
    func attachBus(initial: (BusSession) -> Void, changed: @escaping (BusSession) -> Void) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        busChanged = changed
        lastBusSession = busSessionLocked()
        if let current = lastBusSession { initial(current) }
        armIdleCheckLocked()
    }

    func detachBus() {
        sessionLock.lock()
        busChanged = nil
        lastBusSession = nil
        idleCheckArmed = false
        idleCheckGeneration += 1
        sessionLock.unlock()
        idleTimer.cancel()
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func busSessionLocked() -> BusSession? {
        guard let current = sessionMetadata, !current.sessionId.isEmpty else { return nil }
        return BusSession(sessionId: current.sessionId,
                          creationDate: current.sessionCreationDate,
                          // A session held until an error may never be sent, so replay does not record it.
                          kept: _isSessionSampledIn && !_isSessionErrorOnly,
                          idle: busIdle)
    }

    /// Reports the session if it differs from what the bus last heard. PRECONDITION: caller holds `sessionLock`.
    private func publishBusSessionLocked() {
        guard let changed = busChanged, let current = busSessionLocked(), current != lastBusSession else { return }
        lastBusSession = current
        changed(current)
    }

    /// Arms the idle check at `lastActivity + timeout` unless one is already armed: an armed check that
    /// runs early re-arms itself, so activity only has to move `lastActivity`. PRECONDITION: caller holds `sessionLock`.
    private func armIdleCheckLocked() {
        guard busChanged != nil, !idleCheckArmed else { return }
        idleCheckArmed = true
        idleCheckGeneration += 1
        let generation = idleCheckGeneration
        let delay = max(0, lastActivity.addingTimeInterval(idleInterval).timeIntervalSinceNow)
        scheduleIdleCheck(delay) { [weak self] in self?.runIdleCheck(generation) }
    }

    private func runIdleCheck(_ generation: Int) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard busChanged != nil, idleCheckArmed, generation == idleCheckGeneration else { return }
        idleCheckArmed = false
        guard isIdle else { return armIdleCheckLocked() }
        busIdle = true
        publishBusSessionLocked()
    }
    
    public convenience init() {
        self.init(snapshotStore: SessionSnapshotStore())
    }

    /// The manager the SDK starts with: its first session adopts the id minted at image load, and
    /// every session it starts is written into the crash context.
    @usableFromInline
    static func forLaunch() -> SessionManager {
        SessionManager(snapshotStore: SessionSnapshotStore(),
                       launchSessionId: CRXCrashBootstrap.claimLaunchSession(),
                       crashStampObserver: CrashContextSession.write)
    }

    internal init(snapshotStore: SessionSnapshotStore,
                  launchSessionId: String? = nil,
                  crashStampObserver: ((CrashStamp) -> Void)? = nil) {
        self.snapshotStore = snapshotStore
        self.pendingLaunchSessionId = launchSessionId
        self._crashStampObserver = crashStampObserver
        self.setupSessionMetadata()
        self.lastLaunchSession = self.sessionMetadata.flatMap(LastLaunchSession.init(previousOf:))
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidBecomeActiveNotification),
                                               name: UIApplication.didBecomeActiveNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleTapNotification(notification:)),
                                               name: .cxRumNotificationUserActions,
                                               object: nil)
    }
    
    func doesSessionHasRecording() -> Bool {
        return self.hasRecording
    }

    /// The latest recorded sessions, oldest session first; only the current and the previous one matter. Process-wide,
    /// so a re-init, which builds a new manager, still reports them. Guarded by `recordedSessionsLock`.
    private static var recordedSessions: [String] = []
    private static let recordedSessionsLock = NSLock()

    private static func isRemembered(_ sessionId: String) -> Bool {
        recordedSessionsLock.lock()
        defer { recordedSessionsLock.unlock() }
        return recordedSessions.contains(sessionId)
    }

    /// Replay recorded `sessionId`. The latest two stay remembered so a late event of the previous session still reports it.
    func markRecorded(_ sessionId: String) {
        // Read before `recordedSessionsLock`: `reset()` takes that lock inside `sessionLock`.
        let live = currentSessionId
        Self.recordedSessionsLock.lock()
        Self.recordedSessions.removeAll { $0 == sessionId }
        // A session that is not live is older than the live one, so it goes before it and is evicted first.
        let liveIndex = sessionId == live ? nil : live.flatMap { Self.recordedSessions.firstIndex(of: $0) }
        Self.recordedSessions.insert(sessionId, at: liveIndex ?? Self.recordedSessions.endIndex)
        if Self.recordedSessions.count > 2 { Self.recordedSessions.removeFirst(Self.recordedSessions.count - 2) }
        Self.recordedSessionsLock.unlock()
        // One locked step, so a rotation cannot land between the check and the set and flag the new session.
        sessionLock.lock()
        let isLive = sessionMetadata?.sessionId == sessionId
        afterRecordedSessionRead?()
        let changed = isLive && !_hasRecording
        if isLive { _hasRecording = true }
        // The session list reads hasRecording off snapshot events only, so the next event is one
        // (a nil throttle promotes it, as on rotation).
        if changed { lastSnapshotEventTime = nil }
        markEndedRecordedLocked(sessionId)
        sessionLock.unlock()
        if changed { notifyCountersChanged() }
    }

    /// Replay recorded `sessionId`, which may have ended longer ago than the previous session: a session
    /// that sent nothing is not named, so the one named can be older.
    func markEndedRecorded(_ sessionId: String) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        markEndedRecordedLocked(sessionId)
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func markEndedRecordedLocked(_ sessionId: String) {
        if let ended = unsentEndedSession, ended.id == sessionId { unsentEndedSession = ended.recorded }
        if let prev = prevSession, prev.id == sessionId, !prev.hasRecording {
            prevSession = prev.recorded
            notifyCrashStampLocked()
        }
    }

    /// Whether an event of `sessionId` reports a recording. Asked against the event's own session, not the live one;
    /// a session of an earlier launch (a recovered crash or hang) answers from its persisted record.
    func hasRecording(forSession sessionId: String) -> Bool {
        return Self.isRemembered(sessionId) || snapshotStore.earlierLaunchRecord(for: sessionId)?.hasRecording == true
    }

    /// Whether `sessionId` is the live session or the one right before it, after any rotation that is due.
    /// Until this launch first rotates, the one before it is the session the last launch ended in.
    func isCurrentOrPreviousSession(_ sessionId: String) -> Bool {
        _ = getSessionMetadata()
        sessionLock.lock()
        defer { sessionLock.unlock() }
        let previous = prevSessionMetadata.map { $0.sessionId } ?? _lastLaunchSession?.sessionId
        return sessionMetadata?.sessionId == sessionId || previous == sessionId
    }
    
    public func incrementErrorCounter() {
        countersLock.lock()
        errorCount += 1
        countersLock.unlock()
        notifyCountersChanged()
    }

    public func decrementErrorCounter() {
        countersLock.lock()
        let changed = errorCount > 0
        if changed {
            errorCount -= 1
        }
        countersLock.unlock()
        if changed { notifyCountersChanged() }
    }
    
    public func incrementClickCounter() {
        countersLock.lock()
        clickCount += 1
        countersLock.unlock()
        notifyCountersChanged()
    }

    /// The live session id as it stands, without the rotation check `getSessionMetadata` runs.
    /// nil when there is none, or after shutdown.
    var currentSessionId: String? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let id = sessionMetadata?.sessionId, !id.isEmpty else { return nil }
        return id
    }
    
    /// Whether `sessionId` is the session the counters and snapshot throttle currently describe.
    /// A plain read, without `getSessionMetadata()`'s rotation check: asking which session an
    /// exported span belongs to must not itself rotate the session.
    func isLiveSession(_ sessionId: String) -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return sessionMetadata?.sessionId == sessionId
    }

    public func getPrevSessionMetadata() -> SessionMetadata? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return self.prevSessionMetadata
    }

    /// Key/value pairs to record on a span for the current and previous session.
    ///
    /// CRITICAL: routes through `getSessionMetadata()` so the 1-hour rotation check fires
    /// at span-emission time. Direct `self.sessionMetadata` reads bypass rotation and
    /// produce stale `session_id`s on every span (the 24h-session bug). Both `Span` and
    /// `SpanBuilder` call sites should iterate this list rather than hand-rolling the
    /// attribute writes — keeps the rotation invariant and the prev-session breadcrumbs
    /// in one place.
    ///
    /// Two-phase to keep both invariants:
    ///   1. Trigger rotation first via `getSessionMetadata()` (which releases the lock
    ///      before firing any rotation callbacks — see `setupSessionMetadata`).
    ///   2. Briefly re-acquire the lock to snapshot current + prev together so a
    ///      concurrent rotation can't wedge between them and produce a span where
    ///      `prev_session_id` equals the just-emitted `session_id`.
    ///
    /// Returns an empty array when no current session is available; callers can still
    /// emit the span — only the session attributes are skipped.
    func sessionSpanAttributes() -> [(key: String, value: String)] {
        _ = getSessionMetadata()

        sessionLock.lock()
        let current = self.sessionMetadata
        let prev = self.prevSession
        let sampledIn = self._isSessionSampledIn
        let errorOnly = self._isSessionErrorOnly
        sessionLock.unlock()

        var attrs: [(key: String, value: String)] = []
        if let current {
            attrs.append((Keys.sessionId.rawValue, current.sessionId))
            attrs.append((Keys.sessionCreationDate.rawValue, String(Int(current.sessionCreationDate))))
            attrs.append((Keys.spanSessionSampledIn.rawValue, String(sampledIn)))
            attrs.append((Keys.spanSessionOnlyWithErrorMode.rawValue, String(errorOnly)))
        }
        attrs += PrevSession.spanAttributes(of: prev).compactMap { attr in attr.value.map { (attr.key, $0) } }
        return attrs
    }

    internal var lastLaunchSession: LastLaunchSession? {
        get {
            sessionLock.lock()
            defer { sessionLock.unlock() }
            return _lastLaunchSession
        }
        set {
            sessionLock.lock()
            defer { sessionLock.unlock() }
            _lastLaunchSession = newValue
        }
    }

    /// The live session's id, sampling decision and error-only mode, read together after any rotation
    /// that is due, so they always describe one session. nil when there is no session.
    func liveSessionSampling() -> (sessionId: String, sampledIn: Bool, errorOnly: Bool)? {
        _ = getSessionMetadata()
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let current = self.sessionMetadata else { return nil }
        return (current.sessionId, self._isSessionSampledIn, self._isSessionErrorOnly)
    }

    /// Everything a span made in session `sessionId` records about it — the live session or one of the last
    /// few that ended — for a request that started in it, read in one locked step after any rotation that is
    /// due. The span is made afterwards, so this stamp overrides whatever session it was made in.
    /// nil when it is neither: the request's session is gone, and it must not be reported in another one.
    func startSessionSpanAttributes(_ sessionId: String) -> [(key: String, value: AttributeValue?)]? {
        _ = getSessionMetadata()
        sessionLock.lock()
        defer { sessionLock.unlock() }
        let stamp = self.sessionMetadata?.sessionId == sessionId
            ? liveSessionStampLocked()
            : self.endedSessions.last { $0.sessionId == sessionId }
        return stamp?.spanAttributes
    }

    /// Whether `sessionId` — the live session or one of the last few that ended — is held until an
    /// error; nil for a session it does not know. A plain read, without the rotation check: asking
    /// about an exported event must not itself rotate the session.
    func errorOnlyMode(of sessionId: String) -> Bool? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if sessionMetadata?.sessionId == sessionId { return _isSessionErrorOnly }
        return endedSessions.last { $0.sessionId == sessionId }?.errorOnly
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func liveSessionStampLocked() -> SessionStamp? {
        guard let current = self.sessionMetadata else { return nil }
        return SessionStamp(sessionId: current.sessionId,
                            creationDate: current.sessionCreationDate,
                            sampledIn: self._isSessionSampledIn,
                            errorOnly: self._isSessionErrorOnly,
                            prevSession: self.prevSession,
                            view: self.viewProvider?())
    }

    public func getErrorCount() -> Int {
        countersLock.lock()
        defer { countersLock.unlock() }
        return errorCount
    }
    
    public func getClickCount() -> Int {
        countersLock.lock()
        defer { countersLock.unlock() }
        return clickCount
    }
    
    public func getSessionMetadata() -> SessionMetadata? {
        // Rotation is purely time-based: if the session is older than 1h, rotate
        // regardless of activity state. Idle state gates *export* (see
        // CoralogixExporter.export), not rotation — the two concerns are
        // independent. The previous `isIdle == false` guard meant an idle session
        // could persist for days and then leak its stale ID onto the next
        // emitted span (24h-session bug).
        //
        // Staleness check AND rotation happen under a single lock acquisition so
        // two concurrent callers can't both see the stale gate and both rotate.
        // Callbacks are captured here and fired AFTER the unlock — see
        // `setupSessionMetadata` for the rationale.
        sessionLock.lock()
        var pending: RotationPendingCallbacks? = nil
        if let creationDate = self.sessionMetadata?.sessionCreationDate,
           self.hasAnHourPassed(since: creationDate) {
            pending = performRotationLocked()
            publishBusSessionLocked()
            armIdleCheckLocked()
        }
        let result = self.sessionMetadata
        sessionLock.unlock()

        if let pending {
            fireRotationCallbacks(pending)
        }
        return result
    }
    
    /// The live session as the one after it names it, or the one before it when the live one sent
    /// nothing that is shown: it was sampled out, was held for an error that never came, or started while
    /// the user was away and had no event. nil when there is none, or after shutdown.
    /// PRECONDITION: caller holds `sessionLock`.
    private func liveAsPrevSessionLocked() -> PrevSession? {
        guard let live = liveIdentityLocked() else { return nil }
        return liveSentSomethingLocked() ? live : prevSession
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func liveIdentityLocked() -> PrevSession? {
        guard let live = sessionMetadata, !live.sessionId.isEmpty else { return nil }
        return PrevSession(id: live.sessionId, creationDate: live.sessionCreationDate, hasRecording: Self.isRemembered(live.sessionId))
    }

    public func shutdown() {
        sessionLock.lock()
        self.sessionMetadata = SessionMetadata(sessionId: "",
                                               sessionCreationDate: 0,
                                               using: KeychainManager())
        // Symmetric with rotation: with the session id blanked the token could never
        // be consumed again, so it would otherwise outlive the teardown still holding
        // the user's identity.
        self._pendingSnapshotTrigger = nil
        notifyCrashStampLocked()
        sessionLock.unlock()
        self.reset()
    }
    
    public func reset() {
        countersLock.lock()
        self.errorCount = 0
        self.clickCount = 0
        countersLock.unlock()
        // Runs after a rotation released the lock: a recording replay already reported for the new session stays.
        // Read and set in one locked step: a RecordingStarted for the new session cannot land in between.
        sessionLock.lock()
        _hasRecording = sessionMetadata.map { Self.isRemembered($0.sessionId) } ?? false
        sessionLock.unlock()
        notifyCountersChanged()
    }
    
    @objc private func appDidBecomeActiveNotification(notification: Notification) {
        self.updateActivityTime()
    }
    
    @objc func handleTapNotification(notification: Notification) {
        self.updateActivityTime()
    }
    
    private func hasAnHourPassed(since timeInterval: TimeInterval) -> Bool {
        // If the time is 0, treat it as invalid or "not passed"
        guard timeInterval > 0 else {
            return false
        }
        
        let dateFromInterval = Date(timeIntervalSince1970: timeInterval)
        let currentDate = Date()

        // Calculate the difference in seconds between the current date and the date from the interval
        let timeDifference = currentDate.timeIntervalSince(dateFromInterval)

        // Check if this difference is at least the max session age
        return timeDifference >= Self.maxSessionAge
    }
    
    /// Captured callback references + the new session id from a rotation that
    /// happened under `sessionLock`. The caller must invoke `fireRotationCallbacks`
    /// AFTER releasing `sessionLock` so callbacks never run while the lock is held.
    private struct RotationPendingCallbacks {
        let endedCallback: (() -> Void)?
        let priorExisted: Bool
        let newSessionId: String?
        let samplingCallback: ((String, Bool) -> Void)?
        /// Captured under the same lock acquisition as the roll, so it is the decision belonging to
        /// this rotation and not whatever a later one may already have replaced it with.
        let sampledIn: Bool
    }

    /// Performs the session rotation. PRECONDITION: caller must already hold
    /// `sessionLock`. Returns the captured callbacks so the caller can fire them
    /// after releasing the lock. Keeping the gate-check (in the caller) and the
    /// mutation here under the SAME lock acquisition prevents two concurrent
    /// callers from both seeing a stale gate and both rotating.
    private func performRotationLocked() -> RotationPendingCallbacks {
        let priorExisted = (self.sessionMetadata != nil)
        let endedCb = self.sessionEndedCallback

        if let ending = liveSessionStampLocked() {
            self.endedSessions.append(ending)
            if self.endedSessions.count > Self.endedSessionsKept {
                self.endedSessions.removeFirst(self.endedSessions.count - Self.endedSessionsKept)
            }
        }
        self.unsentEndedSession = liveSentSomethingLocked() ? nil : liveIdentityLocked()
        self.prevSession = liveAsPrevSessionLocked()
        self.liveStartedWhileAway = isUserAwayLocked(at: Date())
        self.prevSessionMetadata = self.sessionMetadata
        // A rotation counts as activity, as on Android: export and the bus both see the new session live.
        self.busIdle = false
        self.lastActivity = Date()
        if let ended = self.prevSessionMetadata?.sessionId, !ended.isEmpty {
            self.endedSessionIdCallback?(ended)
        }
        let newSessionId = self.pendingLaunchSessionId ?? UUID().uuidString.lowercased()
        self.pendingLaunchSessionId = nil
        self.sessionMetadata = SessionMetadata(sessionId: newSessionId,
                                               sessionCreationDate: Date().timeIntervalSince1970,
                                               using: KeychainManager())
        // Roll the new session's sampling decision under the same lock acquisition that
        // replaces the session identity, so no span can observe a fresh session_id with
        // the previous session's sampling decision (or vice versa). Absent roller (before
        // startup installs it) keeps the seeded/default value.
        if let samplingRoller = self.samplingRoller {
            applySamplingLocked(samplingRoller())
        }
        // Published before the keychain write below, which can stall: a hang there belongs to
        // the session this rotation has already started.
        publishCrashStampSnapshotLocked()
        if self.samplingRoller != nil {
            persistSessionSamplingLocked()
        }
        // Reset snapshot-throttle so the fresh session can emit its first
        // snapshot immediately. CxRumBuilder.buildSnapshotContextIfNeeded
        // treats nil as "throttle expired", so the next qualifying event
        // (including non-error/non-navigation) fires a snapshot.
        //
        // KNOWN INCONSISTENCY: this write is under sessionLock, but the other
        // accesses to lastSnapshotEventTime in CxRumBuilder.buildSnapshotContextIfNeeded
        // (read at line ~113, write at line ~124) are unsynchronised and run on
        // arbitrary span-emission threads (e.g. URLSession delegates). Optional<Date>
        // is two words on 64-bit, so a torn read concurrent with this reset is
        // theoretically possible — worst case is one skipped or extra snapshot-
        // throttle decision, which is benign for best-effort telemetry. Full
        // synchronisation would require routing CxRumBuilder's accesses through
        // sessionLock-aware accessors; tracked as a follow-up (CX-44589).
        self.lastSnapshotEventTime = nil
        // A pending user-context snapshot must not leak into the fresh session — the
        // nil throttle above already guarantees the new session's first qualifying
        // event emits a snapshot carrying the current user context.
        self._pendingSnapshotTrigger = nil
        notifyCrashStampLocked()

        return RotationPendingCallbacks(
            endedCallback: endedCb,
            priorExisted: priorExisted,
            newSessionId: self.sessionMetadata?.sessionId,
            samplingCallback: self.samplingReevaluationCallback,
            sampledIn: self._isSessionSampledIn
        )
    }

    /// Fires the callbacks captured by `performRotationLocked`. PRECONDITION:
    /// caller must NOT hold `sessionLock`. `NSRecursiveLock` protects same-thread
    /// re-entry into `SessionManager`, but does NOT protect against lock-ordering
    /// deadlocks when a callback synchronously hops to another queue/thread
    /// (e.g., a session listener) that takes its own lock and then waits on
    /// `sessionLock`. Firing outside the lock removes that vector.
    private func fireRotationCallbacks(_ pending: RotationPendingCallbacks) {
        // The "ended" callback only fires when we're rotating an existing
        // session; the very first setup (from `init`) has no prior session
        // to end.
        if pending.priorExisted {
            pending.endedCallback?()
        }
        if let newId = pending.newSessionId {
            pending.samplingCallback?(newId, pending.sampledIn)
        }
    }

    internal func setupSessionMetadata() {
        sessionLock.lock()
        let pending = performRotationLocked()
        publishBusSessionLocked()
        armIdleCheckLocked()
        sessionLock.unlock()

        fireRotationCallbacks(pending)
    }

    /// PRECONDITION: caller holds `sessionLock`.
    private func isUserAwayLocked(at now: Date) -> Bool {
        now.timeIntervalSince(userLastSeen) > idleInterval
    }

    internal func updateActivityTime() {
        // Both the idle check AND the rotation+gate-close happen under a single
        // lock acquisition. The "gate" that prevents repeat rotation is
        // `lastActivity` — until it's updated, every concurrent caller sees
        // `isIdle == true` and would also rotate. Moving the `lastActivity = Date()`
        // write inside the locked region closes the gate atomically with the
        // rotation decision. A side effect: listeners that consult `isIdle`
        // inside their callback now see `false` (lastActivity already updated)
        // — accepted because preserving the old observation order would re-open
        // the race window.
        sessionLock.lock()
        var pending: RotationPendingCallbacks? = nil
        // A user who was away for the timeout returns in a session of their own, also when one that is
        // not idle yet started meanwhile.
        let now = Date()
        let sessionIsOver = isIdle || isUserAwayLocked(at: now)
        // Before the rotation: the session a return starts is not one that started while away.
        userLastSeen = now
        if sessionIsOver {
            Log.d("[SDK] transitioning from idle to active state")
            pending = performRotationLocked()
        }
        lastActivity = Date()
        publishBusSessionLocked()
        armIdleCheckLocked()
        sessionLock.unlock()

        if let pending {
            fireRotationCallbacks(pending)
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self,
                                            name: UIApplication.didBecomeActiveNotification,
                                            object: nil)
        
        NotificationCenter.default.removeObserver(self,
                                                  name: .cxRumNotificationUserActions,
                                                  object: nil)
    }
}

/// Identity and sampling decision of the session that was live when the previous launch ended.
struct LastLaunchSession: Equatable {
    let sessionId: String
    let creationDate: TimeInterval
    /// nil when the previous launch predates the persisted decision.
    let sampledIn: Bool?
    /// nil when the previous launch predates the persisted mode.
    var errorOnly: Bool? = nil
}

extension LastLaunchSession {
    /// Reads the previous-launch fields `SessionMetadata` recovered from the keychain. Only the first
    /// metadata built in a process has them right; later ones hold this launch's earlier sessions.
    init?(previousOf metadata: SessionMetadata) {
        guard let sessionId = metadata.oldSessionId,
              let creationDate = metadata.oldSessionTimeInterval else { return nil }
        self.init(sessionId: sessionId, creationDate: creationDate, sampledIn: metadata.oldSessionSampledIn,
                  errorOnly: metadata.oldSessionErrorOnly)
    }
}

/// A one-shot timer: arming it again cancels the one before, so taps do not pile timers up.
private final class IdleTimer {
    private let lock = NSLock()
    private var pending: DispatchWorkItem?

    func arm(after delay: TimeInterval, _ check: @escaping () -> Void) {
        let item = DispatchWorkItem(block: check)
        lock.lock()
        pending?.cancel()
        pending = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        lock.lock()
        pending?.cancel()
        pending = nil
        lock.unlock()
    }
}
