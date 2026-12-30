//
//  CoralogixExporter.swift
//
//  Created by Coralogix DEV TEAM on 27/03/2024.
//

import Foundation
import UIKit

/// How long the stored copy of an event awaited live outlasts it.
enum AwaitedCopy {
    /// Gone once its hang recovers (an ANR): a session held for an error keeps the event, which
    /// is then its only copy.
    case untilTheHangEnds
    /// Kept on disk until delivered (a React Native fatal): the event goes live as it happens, not
    /// at the end of its session's drain, and the next launch sends the copy if it was not delivered.
    case untilDelivered
}

public class CoralogixExporter: SpanExporter {
    // Written from the caller's thread (set(labels:), setUserContext, setApplicationContext) and
    // read on the span-processing queue and main thread. Copying the struct while another thread
    // replaces its labels dictionary over-releases the storage, so every access takes the lock.
    // Read through getOptions() only; never touch _options directly.
    private var _options: CoralogixExporterOptions
    private let optionsLock = NSLock()

    // Not re-entrant: `body` must not call getOptions().
    private func mutateOptions(_ body: (inout CoralogixExporterOptions) -> Void) {
        optionsLock.lock()
        defer { optionsLock.unlock() }
        body(&_options)
    }
    private var viewManager: ViewManager
    private var sessionManager: SessionManager
    private var networkManager: NetworkProtocol
    private var metricsManager: MetricsManager
    private let appStateManager = AppStateManager()
    /// Set by `CoralogixRum` to its `NetworkManager`; read from the upload thread. Nil means
    /// unknown, treated as online, so a failed upload still counts. A drain that stopped while
    /// offline starts again when the network comes back.
    private weak var _reachability: NetworkReachability?
    private let reachabilityLock = NSLock()
    internal var reachability: NetworkReachability? {
        get { reachabilityLock.lock(); defer { reachabilityLock.unlock() }; return _reachability }
        set {
            newValue?.onReconnect = { [weak self] in self?.resumeErrorOnlyDrains() }
            reachabilityLock.lock(); defer { reachabilityLock.unlock() }
            _reachability = newValue
        }
    }
    /// Built in `init`: the export thread, the error-only drain and the shutdown path all read it,
    /// and must all reach one instance. Replaced only by tests.
    private var _spanUploader: SpanUploading
    private let spanUploaderLock = NSLock()
    var spanUploader: SpanUploading {
        get { spanUploaderLock.lock(); defer { spanUploaderLock.unlock() }; return _spanUploader }
        set { spanUploaderLock.lock(); defer { spanUploaderLock.unlock() }; _spanUploader = newValue }
    }

    /// The OS events are shaped for on upload (`shapedForUpload`). Replaced only by tests, so the
    /// tvOS shape can be checked on iOS.
    private var _os = Global.getOs()
    private let osLock = NSLock()
    var os: String {
        get { osLock.lock(); defer { osLock.unlock() }; return _os }
        set { osLock.lock(); defer { osLock.unlock() }; _os = newValue }
    }

    private let spanProcessingQueue = DispatchQueue(label: Keys.queueSpanProcessingQueue.rawValue)
    // A stored crash's request can stay open for two minutes. Sending it here keeps the
    // caller of `export` (the batch worker, and every flush queued behind it) free; serial so
    // crashes still go out one at a time, in batch order.
    private let storedCrashUploadQueue = DispatchQueue(label: Keys.queueStoredCrashUploadQueue.rawValue)

    /// Per-session sampling decision. `true` while the SDK should export the current session's
    /// non-excluded events; `false` while only events listed in `options.excludeFromSampling`
    /// should pass. Rerolled on every session rotation by `CoralogixRum`.
    private var currentSessionSampledIn: Bool = true
    private let samplingStateLock = NSLock()

    /// What became of each crash event (`crash_event_id`) this process tried to send, per crash,
    /// so a later failed crash is never taken for finished because an earlier one was delivered.
    private var crashUploadOutcomes: [String: CrashUploadOutcome] = [:]
    /// Crash ids already handed to `tracesExporter`, oldest first, so a crash sent again (a
    /// retry, or a later launch in the same process) reaches it once.
    private var forwardedCrashIds: [String] = []
    private static let maxForwardedCrashIds = 256
    private var crashUploadWaiters: [String: (CrashUploadAnswer) -> Void] = [:]
    /// Handlers waiting on a live event's delivery, by its `span_id`: read-only in `beforeSend`,
    /// so it is the one id an event keeps through a hybrid round trip.
    private var liveDeliveryWaiters: [String: (copy: AwaitedCopy, handler: (Bool) -> Void)] = [:]
    /// Stored crashes handed to a hybrid `beforeSend` and not back yet: the span id each was handed
    /// over with, and its `crash_event_id`. Nothing else links a returned event to its file: the
    /// span id is new on every send, and the crash id is not in the encoded event. An entry
    /// outlives the crash pass that made it, so a crash that comes back late is still sent and
    /// settled. Oldest first.
    private var handedCrashes: [(spanId: String, crashId: String)] = []
    private static let maxHandedCrashes = 256
    /// The span ids of hand-overs already answered, oldest first, capped at `maxHandedCrashes`: a
    /// wrapper that hands the same crash back again in a later call would otherwise have it sent
    /// a second time, as a live event. Guarded by `crashUploadLock`.
    private var answeredCrashHandOvers: [String] = []
    private let crashUploadLock = NSLock()
    /// The span ids of `handedCrashes` still out when their exporter retired. Process-wide: after a
    /// re-init the wrapper answers the new instance. Oldest first, capped at `maxHandedCrashes`.
    private static var retiredCrashHandOvers: [String] = []
    private static let retiredCrashHandOversLock = NSLock()

    /// Set when the SDK instance that owns this exporter shuts down. The upload gate is the
    /// process-wide `CoralogixRum.isInitialized`, which a later init reopens; a retired exporter
    /// must still send nothing its batch processor exports after that.
    private let retiredLock = NSLock()
    private var _isRetired = false
    /// Guarded by `retiredLock`. The SDK shuts the exporter down itself, then its batch processor
    /// does again when it stops, possibly after a next SDK started; only the first one clears state.
    private var hasShutDown = false

    /// What sessions held until an error hold, and the drain that sends it once they have one.
    let errorOnlyBuffer: ErrorOnlyBuffer
    let errorOnlyDrain: ErrorOnlyDrain
    /// Spans of error-only sessions waiting to learn whether they are sent now, by span id, for
    /// `tracesExporter`: it sees only what is sent (see `forwardErrorOnlyTraces`). Oldest first.
    var heldTraceSpans: [(spanId: String, span: SpanData)] = []
    /// The span ids of each batch handed to a hybrid `beforeSend` and not back yet, so what the
    /// callback drops is released when the rest returns. Oldest first; under `heldTraceSpansLock`.
    var handedTraceBatches: [Set<String>] = []
    let heldTraceSpansLock = NSLock()
    /// Every batch releases its own spans, so these only bound batches a callback never hands back.
    static let maxHeldTraceSpans = 1_000
    static let maxHandedTraceBatches = 64
    /// Each span's `onlyWithErrorMode` and session id as it was encoded, by span id, for the events
    /// handed to a hybrid `beforeSend`: the mode is put back from here when they return. Oldest first.
    var hybridModes: [(spanId: String, mode: HandedMode)] = []
    let hybridModesLock = NSLock()
    /// Crashes go before the held events of their session. No drain starts until this launch's
    /// stored-crash pass is over (`errorOnlyDrainsReleased`), and a session with a stored crash
    /// not yet delivered or given up (`pendingCrashSessions`, crash id → session id) keeps waiting
    /// after it, for a later pass that delivers the crash.
    private var _errorOnlyDrainsReleased = false
    private var pendingCrashSessions: [String: String] = [:]
    private let errorOnlyGateLock = NSLock()
    var errorOnlyDrainsReleased: Bool {
        get { errorOnlyGateLock.lock(); defer { errorOnlyGateLock.unlock() }; return _errorOnlyDrainsReleased }
        set { errorOnlyGateLock.lock(); defer { errorOnlyGateLock.unlock() }; _errorOnlyDrainsReleased = newValue }
    }

    /// Holds the drains of the sessions these stored crashes (crash id → session id) happened in.
    func awaitStoredCrashes(_ crashSessions: [String: String]) {
        errorOnlyGateLock.lock()
        defer { errorOnlyGateLock.unlock() }
        pendingCrashSessions.merge(crashSessions) { _, new in new }
    }

    /// Which of `sessionIds` may drain now.
    func drainableSessions(_ sessionIds: [String]) -> [String] {
        errorOnlyGateLock.lock()
        defer { errorOnlyGateLock.unlock() }
        guard _errorOnlyDrainsReleased else { return [] }
        let waiting = Set(pendingCrashSessions.values)
        return sessionIds.filter { !waiting.contains($0) }
    }

    /// The crashes `ids` are finished with; returns the sessions that no longer wait on a crash.
    private func settleStoredCrashes(_ ids: Set<String>) -> [String] {
        errorOnlyGateLock.lock()
        defer { errorOnlyGateLock.unlock() }
        let sessions = ids.compactMap { pendingCrashSessions.removeValue(forKey: $0) }
        let waiting = Set(pendingCrashSessions.values)
        return Array(Set(sessions).subtracting(waiting))
    }
    static let maxHybridModes = 5_000
    var isRetired: Bool {
        retiredLock.lock()
        defer { retiredLock.unlock() }
        return _isRetired
    }

    func retire() {
        retiredLock.lock()
        _isRetired = true
        retiredLock.unlock()

        crashUploadLock.lock()
        let stillOut = handedCrashes.map(\.spanId)
        handedCrashes.removeAll()
        crashUploadLock.unlock()
        Self.rememberRetiredCrashHandOvers(stillOut)
    }

    /// Whether the crash is finished with — delivered, refused for good, or dropped by policy —
    /// so its stored copy can be deleted.
    func didConfirmCrashUpload(id: String) -> Bool {
        crashUploadOutcome(id: id)?.isFinished ?? false
    }

    func crashUploadOutcome(id: String) -> CrashUploadOutcome? {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        return crashUploadOutcomes[id]
    }

    /// Calls `handler` once with the answer to the next send of crash `id`. Replaces a handler
    /// still waiting on an earlier send of it.
    func awaitCrashUpload(id: String, _ handler: @escaping (CrashUploadAnswer) -> Void) {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        crashUploadWaiters[id] = handler
    }

    /// Calls `handler` once the live event whose span id is `spanId` has been uploaded, with whether
    /// it was delivered. An event dropped before upload (sampling, `ignoreErrors`, the native
    /// `beforeSend`) never answers; one a hybrid `beforeSend` marks as dropped is answered as
    /// delivered (`settleLiveDelivery`). `copy` says how long the event's stored copy lasts, which
    /// decides whether a session held for an error keeps the event or sends it live.
    func awaitLiveDelivery(spanId: String, copy: AwaitedCopy, _ handler: @escaping (Bool) -> Void) {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        liveDeliveryWaiters[spanId] = (copy, handler)
    }

    /// The stored copy of the awaited event whose span id is `spanId`; nil when nobody awaits it.
    func awaitedCopy(of spanId: String) -> AwaitedCopy? {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        return liveDeliveryWaiters[spanId]?.copy
    }

    /// Answers whoever waits on the delivery of the live event whose span id is `spanId` as
    /// delivered, with no upload of its own: its stored copy must not send it again. Either the
    /// event was kept on disk with its held session, which sends it and retries it from now on, or
    /// a hybrid `beforeSend` dropped it.
    func settleLiveDelivery(of spanId: String) {
        crashUploadLock.lock()
        let waiter = liveDeliveryWaiters.removeValue(forKey: spanId)
        crashUploadLock.unlock()
        waiter?.handler(true)
    }

    private func rememberHandedCrash(_ crashId: String, spanId: String) {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        // `retire()` sets the flag before it empties this table, so a hand-over it already emptied
        // the table for goes straight to the retired list, which keeps its answer from being sent.
        guard !isRetired else {
            Self.rememberRetiredCrashHandOvers([spanId])
            return
        }
        handedCrashes.append((spanId, crashId))
        if handedCrashes.count > Self.maxHandedCrashes {
            handedCrashes.removeFirst(handedCrashes.count - Self.maxHandedCrashes)
        }
    }

    /// The stored crash handed over under `spanId`, taken out of the table: only the first event
    /// or mark to come back for a hand-over is used.
    private func takeHandedCrash(spanId: String) -> String? {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        guard let index = handedCrashes.firstIndex(where: { $0.spanId == spanId }) else { return nil }
        answeredCrashHandOvers.append(spanId)
        if answeredCrashHandOvers.count > Self.maxHandedCrashes {
            answeredCrashHandOvers.removeFirst(answeredCrashHandOvers.count - Self.maxHandedCrashes)
        }
        return handedCrashes.remove(at: index).crashId
    }

    private func wasAnsweredHandOver(spanId: String) -> Bool {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        return answeredCrashHandOvers.contains(spanId)
    }

    /// Whether the stored crash `id` was handed to a hybrid `beforeSend` and has not come back.
    func isAwaitingHybridBeforeSend(crashId id: String) -> Bool {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        return handedCrashes.contains { $0.crashId == id }
    }

    private func resolveLiveDeliveries(of events: [[String: Any]], result: SpanUploadResult) {
        crashUploadLock.lock()
        guard !liveDeliveryWaiters.isEmpty else {
            crashUploadLock.unlock()
            return
        }
        let spanIds = events.compactMap { Self.cxRum(of: $0)?[Keys.spanId.rawValue] as? String }
        let waiters = spanIds.compactMap { liveDeliveryWaiters.removeValue(forKey: $0) }
        crashUploadLock.unlock()
        let delivered = result.disposition == .delivered
        waiters.forEach { $0.handler(delivered) }
    }

    /// Uploads live events and answers whoever waits on their delivery.
    @discardableResult
    private func uploadLive(_ events: [[String: Any]]) -> SpanUploadResult {
        // Everything may have been held for an error.
        guard !events.isEmpty else { return .delivered }
        // Re-checked here: an export can pass the entry check just before shutdown retires this
        // exporter, and a later init reopens the process-wide gate the uploader checks.
        let retired = isRetired
        if !retired { markSessionsSent(in: events) }
        let result = retired ? .notAttempted : spanUploader.upload(shapedForUpload(events), endPoint: self.endPoint)
        resolveLiveDeliveries(of: events, result: result)
        return result
    }

    /// `internal` events do not count: a session with nothing but its init is not shown anywhere.
    private func markSessionsSent(in events: [[String: Any]]) {
        let sessionIds = events.compactMap { event -> String? in
            let cxRum = Self.cxRum(of: event)
            let eventContext = cxRum?[Keys.eventContext.rawValue] as? [String: Any]
            guard eventContext?[Keys.type.rawValue] as? String != CoralogixEventType.internalKey.rawValue else { return nil }
            return (cxRum?[Keys.sessionContext.rawValue] as? [String: Any])?[Keys.sessionId.rawValue] as? String
        }
        Set(sessionIds).forEach(sessionManager.markSent)
    }

    /// Encoded events as the platform's schema accepts them. On tvOS `interaction_context` is
    /// trimmed here rather than when it is built, so `beforeSend` still sees
    /// `is_masked_element`; it also removes any undeclared field a callback added.
    func shapedForUpload(_ events: [[String: Any]]) -> [[String: Any]] {
        guard CxRumPayloadBuilder.isTv(os: os) else { return events }
        return events.map { event in
            Self.updatingContext(.interactionContext, of: event) { $0 = CxRumPayloadBuilder.tvInteractionFields(of: $0) }
        }
    }

    private func recordCrashOutcome(_ answer: CrashUploadAnswer, ids: Set<String>) {
        guard !ids.isEmpty else { return }
        crashUploadLock.lock()
        for id in ids where crashUploadOutcomes[id]?.isFinished != true {
            crashUploadOutcomes[id] = answer.outcome
        }
        let waiters = ids.compactMap { crashUploadWaiters.removeValue(forKey: $0) }
        crashUploadLock.unlock()
        waiters.forEach { $0(answer) }
        if answer.outcome.isFinished {
            startErrorOnlyDrains(settleStoredCrashes(ids))
        }
    }

    /// The spans `tracesExporter` should see: every non-crash span, and each crash only the
    /// first time this process forwards it.
    func spansToForward(_ spans: [SpanData]) -> [SpanData] {
        crashUploadLock.lock()
        defer { crashUploadLock.unlock() }
        return spans.filter { span in
            guard let id = crashEventId(of: span) else { return true }
            guard !forwardedCrashIds.contains(id) else { return false }
            forwardedCrashIds.append(id)
            if forwardedCrashIds.count > Self.maxForwardedCrashIds {
                forwardedCrashIds.removeFirst()
            }
            return true
        }
    }

    /// Resolves the crash spans this exporter itself declined to send — dropped by session
    /// sampling or by `ignoreErrors` — by recording their ids as confirmed. "Confirmed" here
    /// means the report is finished with, whether by delivery or by policy: `completeCrashRecovery`
    /// deletes a stored crash on that flag alone. Without this a crash from a sampled-out session
    /// is re-read, re-emitted and re-dropped on every launch. The native
    /// `beforeSend` dropping a crash during encoding is resolved the same way, in `sendStoredCrash`.
    private func resolveCrashSpansDroppedByPolicy(incoming: Set<String>, surviving spans: [SpanData]) {
        let dropped = incoming.subtracting(crashEventIds(in: spans))
        recordCrashOutcome(CrashUploadAnswer(outcome: .policyDropped), ids: dropped)
    }

    /// Correlation ids of the crash events in this batch, read from the raw span
    /// attribute. The attribute is not mapped into cx_rum, so it stays off the wire.
    private func crashEventIds(in spans: [SpanData]) -> Set<String> {
        Set(spans.compactMap { crashEventId(of: $0) })
    }

    /// Keyed on the correlation id alone: it is stamped only on stored crashes, where an answer is
    /// awaited. A live hybrid crash also sets is_crash, but is sent once and awaits nothing.
    private func crashEventId(of span: SpanData) -> String? {
        span.getAttribute(forKey: Keys.crashEventId.rawValue) as? String
    }

    public init(options: CoralogixExporterOptions,
                sessionManager: SessionManager,
                networkManager: NetworkProtocol,
                viewManager: ViewManager,
                metricsManager: MetricsManager) {
        self._options = options
        self.sessionManager = sessionManager
        self.networkManager = networkManager
        self.viewManager = viewManager
        self.metricsManager = metricsManager
        self.sessionRecorder = LiveSessionRecorder(store: sessionManager.snapshotStore)
        let buffer = ErrorOnlyBuffer(maxRumEvents: options.onlyWithErrorConfig.maxRumEvents)
        // The uploader and the drain reach this exporter weakly, once init has finished.
        let owner = WeakExporter()
        self._spanUploader = SpanUploader(options: options,
                                          isOnline: { owner.exporter?.reachability?.isOnline ?? true })
        self.errorOnlyBuffer = buffer
        self.errorOnlyDrain = ErrorOnlyDrain(buffer: buffer,
                                             isOnline: { owner.exporter?.reachability?.isOnline ?? true },
                                             upload: { owner.exporter?.uploadHeld($0) ?? .notAttempted },
                                             cancelUpload: { owner.exporter?.spanUploader.cancelHeldEventUploads() })

        self.sessionManager.viewProvider = { [weak self] in
            self?.viewManager.currentView ?? (nil, nil)
        }
        owner.exporter = self
        self.sessionManager.endedSessionIdCallback = { [weak self] ended in
            self?.errorOnlyBuffer.endSession(ended)
        }
        self.sessionManager.sessionEndedCallback = { [weak self] in
            // Before the resets: they clear what the ended session's record must keep.
            self?.recordEndedSession()
            self?.viewManager.reset()
            self?.sessionManager.reset()
        }
        self.sessionManager.countersChanged = { [weak self] in
            self?.recordLiveSession()
        }
        self.appStateManager.onChange = { [weak self] in
            self?.recordAppStateForCrash()
            self?.recordLiveSession()
        }
        self.recordAppStateForCrash()
        self.foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
                self?.resumeErrorOnlyDrains()
            }
    }

    private var foregroundObserver: NSObjectProtocol?

    deinit {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    /// Writes the live session's record; called whenever what a crash would report changes.
    let sessionRecorder: LiveSessionRecorder

    /// Records the live session as it stands when the write runs. A write that runs after the
    /// session it was scheduled for has ended writes nothing: the ended session got its final
    /// record from `recordEndedSession`, and the live one gets its own write from the rotation.
    func recordLiveSession() {
        guard let sessionId = sessionManager.currentSessionId else { return }
        sessionRecorder.record { [weak self] in
            guard let self, self.sessionManager.currentSessionId == sessionId else { return nil }
            return self.sessionRecord(sessionId)
        }
    }

    private func recordAppStateForCrash() {
        CrashContextAppState.write { self.appStateManager.isForeground }
    }

    /// The final record of the session a rotation just ended, taken before its counters reset.
    private func recordEndedSession() {
        guard let ended = sessionManager.getPrevSessionMetadata()?.sessionId, !ended.isEmpty else { return }
        var record = sessionRecord(ended)
        // Its own flag: the live one may already describe the new session.
        record.hasRecording = sessionManager.hasRecording(forSession: ended)
        sessionRecorder.record { record }
    }

    /// What a crash right now would report about `sessionId`. View reads go through
    /// `ViewManager`'s queue after any change already submitted to it, so they see that change.
    private func sessionRecord(_ sessionId: String) -> SessionSnapshotRecord {
        let options = getOptions()
        let view = viewManager.currentView
        return SessionSnapshotRecord(sessionId: sessionId,
                                     errorCount: sessionManager.getErrorCount(),
                                     viewCount: viewManager.getUniqueViewCount(),
                                     actionCount: sessionManager.getClickCount(),
                                     hasRecording: sessionManager.doesSessionHasRecording(),
                                     viewName: view.name,
                                     viewNumber: view.name == nil ? nil : view.number,
                                     appName: options.application,
                                     appVersion: options.version,
                                     osVersion: Global.osVersionInfo(),
                                     isForeground: appStateManager.isForeground)
    }

    var pendingSpans: [SpanData] = []
    var endPoint: String {
      return "\(getOptions().coralogixDomain.rawValue)\(Global.coralogixPath.rawValue)"
    }
    
    public func getOptions() -> CoralogixExporterOptions {
        optionsLock.lock()
        defer { optionsLock.unlock() }
        return _options
    }
    
    public func getViewManager() -> ViewManager {
        return self.viewManager
    }
    
    internal func getAppStateManager() -> AppStateManager {
        return self.appStateManager
    }
    
    public func getSessionManager() -> SessionManager {
        return self.sessionManager
    }
    
    public func set(cxView: CXView) {
        if cxView.state == .notifyOnAppear {
            self.viewManager.set(cxView: cxView)
        } else if cxView.state == .notifyOnDisappear {
            self.viewManager.set(cxView: nil)
        }
        self.recordLiveSession()
    }
    
    public func update(userContext: UserContext?) {
        mutateOptions { $0.userContext = userContext }
    }
    
    public func update(labels: [String: Any]) {
        mutateOptions { $0.labels = labels }
    }
    
    public func update(view: ViewManager) {
        self.viewManager = view
    }
    
    /// Returns whether the application name changed, judged in the same hold as the write.
    @discardableResult
    public func update(application: String, version: String) -> Bool {
        var changed = false
        mutateOptions {
            changed = $0.application != application
            $0.version = version
            $0.application = application
        }
        self.recordLiveSession()
        return changed
    }

    /// Updates the per-session sampling decision. Called once at init and again on every session
    /// rotation. The gating logic that drops non-excluded events when `sampledIn == false` is
    /// wired in `export()` separately; this method only stores the decision.
    internal func updateSessionSampling(sampledIn: Bool) {
        samplingStateLock.lock()
        let changed = self.currentSessionSampledIn != sampledIn
        self.currentSessionSampledIn = sampledIn
        samplingStateLock.unlock()
        if changed {
            Log.d("[SDK] sampling decision updated: sampledIn=\(sampledIn)")
        }
    }

    internal func isCurrentSessionSampledIn() -> Bool {
        samplingStateLock.lock()
        defer { samplingStateLock.unlock() }
        return self.currentSessionSampledIn
    }
    
    internal func sendBeforeSendData(data: [[String: Any]]) {
        // A malformed drop mark is left out before anything reads its span id, so it releases
        // nothing: a stored crash it stands for stays out, as if never handed back.
        let answers = data.filter { !Self.isMalformedDropMark($0) }
        let returnedIds = Set(answers.compactMap(Self.spanId))
        let live = settlingHandOvers(in: answers, returnedIds: returnedIds).filter(Self.isUploadable)
        let rebuilt = live.compactMap(restoringErrorOnlyMode).map(rebuildOtelSpanAttributes)
        // What the callback dropped from the batches these came back from is released with them.
        self.uploadLive(self.routeErrorOnly(rebuilt, releasing: returnedIds.union(takeHandedTraceBatches(returnedIds))))
    }

    /// Takes out of what a hybrid `beforeSend` handed back everything that is not a live event to
    /// upload, and returns the rest: the marks of the events it dropped (`beforeSendDropped`), and
    /// the stored crashes it kept, each sent in a request of its own. A mark wins over an event
    /// handed back under the same span id.
    private func settlingHandOvers(in answers: [[String: Any]], returnedIds: Set<String>) -> [[String: Any]] {
        let returned = Self.droppingAnswersToRetiredHandOvers(answers, returnedIds: returnedIds)
        var settled = Set(returned.filter(Self.isDropMark).compactMap(Self.spanId))
        settleDropMarks(settled)

        var live: [[String: Any]] = []
        // The mark is input only: a `false` one is not sent on with the event it came on.
        for event in returned where !Self.isDropMark(event) {
            let event = event.filter { $0.key != Keys.beforeSendDropped.rawValue }
            let spanId = Self.spanId(of: event)
            if let spanId, settled.contains(spanId) { continue }
            guard let spanId, let crashId = takeHandedCrash(spanId: spanId) else {
                if let spanId, wasAnsweredHandOver(spanId: spanId) {
                    Log.d("[CoralogixExporter] a stored crash came back again after it was answered — dropped")
                    continue
                }
                live.append(event)
                continue
            }
            settled.insert(spanId)
            sendReturnedCrash(event, id: crashId, spanId: spanId)
        }
        return live
    }

    /// A mark settles what its span id was handed over for and uploads nothing: a stored crash is
    /// finished with, so its file is deleted; a live event with a stored copy (a React Native
    /// fatal at crash time) has the drop noted in that copy, which the next launch still needs to
    /// remove the native report of the same process.
    private func settleDropMarks(_ spanIds: Set<String>) {
        releaseErrorOnlyModes(of: spanIds)
        for spanId in spanIds {
            if let crashId = takeHandedCrash(spanId: spanId) {
                settleStoredCrashTrace(spanId: spanId, sent: false)
                recordCrashOutcome(CrashUploadAnswer(outcome: .policyDropped), ids: [crashId])
            } else {
                settleLiveDelivery(of: spanId)
            }
        }
    }

    /// Only a JSON `true`: through `NSNumber` bridging a numeric 1 would also read as `true`.
    private static func isDropMark(_ item: [String: Any]) -> Bool {
        guard let mark = item[Keys.beforeSendDropped.rawValue] else { return false }
        return CFGetTypeID(mark as CFTypeRef) == CFBooleanGetTypeID() && mark as? Bool == true
    }

    /// An item that carries the mark key with anything but a JSON `true`, and has no event type:
    /// a wrapper's mark gone wrong, not an event a `beforeSend` kept. Uploaded, it would send a
    /// skeleton. An event the customer's `beforeSend` returned without a type, and no mark key, is
    /// still sent, as on the native path.
    private static func isMalformedDropMark(_ item: [String: Any]) -> Bool {
        guard item[Keys.beforeSendDropped.rawValue] != nil, !isDropMark(item) else { return false }
        let eventContext = cxRum(of: item)?[Keys.eventContext.rawValue] as? [String: Any]
        if let type = eventContext?[Keys.type.rawValue] as? String, !type.isEmpty { return false }
        Log.d("[CoralogixExporter] a malformed drop mark handed back by beforeSend — dropped")
        return true
    }

    /// `answers` without those to a stored crash handed over by an exporter since retired, events
    /// and marks alike. That crash's file is still on disk, and this instance's own pass hands it
    /// over again, so the answer is not needed; treated as a live event, it would send the crash
    /// a second time.
    private static func droppingAnswersToRetiredHandOvers(_ answers: [[String: Any]],
                                                          returnedIds: Set<String>) -> [[String: Any]] {
        let answeredRetired = takeRetiredCrashHandOvers(returnedIds)
        guard !answeredRetired.isEmpty else { return answers }
        Log.d("[CoralogixExporter] \(answeredRetired.count) stored crash(es) came back to a shut-down SDK instance — this instance hands them over again")
        return answers.filter { spanId(of: $0).map { !answeredRetired.contains($0) } ?? true }
    }

    private static func rememberRetiredCrashHandOvers(_ spanIds: [String]) {
        guard !spanIds.isEmpty else { return }
        retiredCrashHandOversLock.lock()
        defer { retiredCrashHandOversLock.unlock() }
        retiredCrashHandOvers.append(contentsOf: spanIds)
        if retiredCrashHandOvers.count > maxHandedCrashes {
            retiredCrashHandOvers.removeFirst(retiredCrashHandOvers.count - maxHandedCrashes)
        }
    }

    /// Which of `spanIds` a retired exporter handed a stored crash over under, taken out of the list.
    private static func takeRetiredCrashHandOvers(_ spanIds: Set<String>) -> Set<String> {
        retiredCrashHandOversLock.lock()
        defer { retiredCrashHandOversLock.unlock() }
        let taken = spanIds.intersection(retiredCrashHandOvers)
        retiredCrashHandOvers.removeAll { taken.contains($0) }
        return taken
    }

    /// Whether a returned event can be serialized for upload. A `beforeSend` can hand back a value
    /// JSON cannot carry (a NaN, a non-string key); one such event must not cost the rest of its batch.
    private static func isUploadable(_ event: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(event) else {
            Log.e("[CoralogixExporter] an event handed back by beforeSend is not valid JSON — dropped")
            return false
        }
        return true
    }

    /// A stored crash a hybrid `beforeSend` handed back. Whether it still is its session's error is
    /// decided on what came back, as it is after the native `beforeSend`.
    private func sendReturnedCrash(_ event: [String: Any], id: String, spanId: String) {
        guard let restored = restoringErrorOnlyMode(in: event) else {
            // The customer's beforeSend took it out of its session, and would again on every
            // launch, so it is finished with like a crash that beforeSend dropped.
            Log.e("[CoralogixExporter] stored crash \(id) came back from beforeSend without its session — dropped")
            settleStoredCrashTrace(spanId: spanId, sent: false)
            recordCrashOutcome(CrashUploadAnswer(outcome: .policyDropped), ids: [id])
            return
        }
        sendOrHoldStoredCrash([restored], id: id, spanId: spanId, ifNothingIsLeft: .policyDropped)
    }

    /// Hybrid (`beforeSendCallBack`) path: spans are encoded *before* the JS edit and the
    /// edited batch is handed back here to upload verbatim, so `otelSpan.attributes` would
    /// otherwise stay stale while `text.cx_rum` reflects the edit. Rebuild the attributes from
    /// the final (edited) `cx_rum` — the same call the native single-event path makes in
    /// `CxSpan.getDictionary()` — so both destinations of a span carry identical values.
    ///
    /// Rebuilding from the `cx_rum` dict (a lossy view of the `CxRum` struct, e.g.
    /// `CxRumPayloadBuilder` omits `error_context` for non-error events) intentionally matches
    /// what `text.cx_rum` carries: the hybrid path is always "edit in play," so consistency
    /// between the two destinations is the goal, not preserving struct-only fields.
    ///
    /// `page_url`/`page_fragments` are preserved from the encode-time attributes rather than
    /// re-derived from the live `viewManager`: the span belongs to the view active when it was
    /// created, and re-reading here could drift if the native view advanced during the bridge
    /// round-trip.
    /// Events without `instrumentation_data` (anything but network-request / custom-span) are
    /// returned unchanged.
    private func rebuildOtelSpanAttributes(in event: [String: Any]) -> [String: Any] {
        guard var instrumentationData = event[Keys.instrumentationData.rawValue] as? [String: Any],
              var otelSpan = instrumentationData[Keys.otelSpan.rawValue] as? [String: Any],
              let cxRum = Self.cxRum(of: event) else {
            return event
        }
        let previousAttributes = otelSpan[Keys.attributes.rawValue] as? [String: Any] ?? [:]
        otelSpan[Keys.attributes.rawValue] = OtelSpan.rebuiltAttributes(
            fromCxRumDict: cxRum,
            preservingPageFrom: previousAttributes,
            sdkVersion: CoralogixRum.mobileSDK.sdkFramework.version
        )
        instrumentationData[Keys.otelSpan.rawValue] = otelSpan
        var result = event
        result[Keys.instrumentationData.rawValue] = instrumentationData
        return result
    }
    
    #if DEBUG
    /// Test-only: when set, invoked with spans at the start of export (for integration tests). Not compiled in Release.
    static var testExportCallback: (([SpanData]) -> Void)?
    #endif

    public func export(spans: [SpanData], explicitTimeout: TimeInterval?) -> SpanExporterResultCode {
        guard !isRetired else {
            Log.d("[SDK] Exporter of a shut-down SDK instance — dropping \(spans.count) span(s)")
            return .success
        }
        #if DEBUG
        Self.testExportCallback?(spans)
        #endif
        // An idle session drops its live spans, but a stored crash belongs to the session it
        // happened in and still goes out.
        let isIdle = self.sessionManager.isIdle
        let spans = isIdle ? spans.filter { crashEventId(of: $0) != nil } : spans
        if isIdle {
            Log.d("[SDK] Session is idle, exporting only stored crashes (\(spans.count))")
        }
        if spans.isEmpty {
            return .success
        }

        // Per-session sampling: a span stamped sampled-out proceeds only if its event_type is
        // opted into options.excludeFromSampling, or it is `internal`
        // and that list is non-empty (see `passesSessionSampling`). Paired with the
        // propagate-only network check, which catches the case sampling cannot. Placed above
        // URL/error filters and the tracesExporter callback so hybrid + external OTLP consumers
        // inherit the same behavior.
        // Crash correlation ids present before any filter runs: a crash span this method decides
        // not to send still has to be resolved, see `resolveCrashSpansDroppedByPolicy`.
        let incomingCrashIds = self.crashEventIds(in: spans)

        var filterSpans = spans.filter { self.passesSessionSampling($0) && self.reportsNetworkEvents($0) }
        if filterSpans.count != spans.count {
            Log.d("[CoralogixExporter] export: \(spans.count) in, \(filterSpans.count) after sampling and network-reporting filters")
        }
        if filterSpans.isEmpty {
            resolveCrashSpansDroppedByPolicy(incoming: incomingCrashIds, surviving: [])
            return .success
        }

        // ignore Urls
        filterSpans = filterSpans.filter { self.shouldRemoveSpan(span: $0) }
        if filterSpans.isEmpty {
            resolveCrashSpansDroppedByPolicy(incoming: incomingCrashIds, surviving: [])
            return .failure
        }

        // ignore Error
        filterSpans = filterSpans.filter { self.shouldFilterIgnoreError(span: $0) }

        // After the ignoreUrls filter, which matches the URL as the app sent it, and before
        // anything that reads or forwards the span: tracesExporter, encoding, beforeSend.
        let masker = UrlMasker.Masker(getOptions().urlMasking)
        filterSpans = filterSpans.map { Self.maskingUrls(in: $0, masker: masker) }

        // Deduplicated by span id in batch order, so stored crashes go out newest first, as
        // recovery emitted them.
        var seenSpanIds = Set<SpanId>()
        let uniqueSpans = filterSpans.filter { seenSpanIds.insert($0.spanId).inserted }

        resolveCrashSpansDroppedByPolicy(incoming: incomingCrashIds, surviving: uniqueSpans)

        guard !uniqueSpans.isEmpty else { return .failure }

        let options = getOptions()
        // Invoke tracesExporter callback if configured (additive OTLP export path).
        // This provides raw SpanData for external OTLP consumers and does NOT affect
        // the CX log pipeline — instrumentation_data is always preserved.
        if options.tracesExporter != nil {
            forwardTraces(spansToForward(holdingErrorOnlyTraces(of: uniqueSpans)))
        }

        // Each stored crash goes in a request of its own, so a reject of the live batch (a
        // 413, say) or of another crash cannot take it down with it.
        let crashSpans = uniqueSpans.filter { crashEventId(of: $0) != nil }
        let liveSpans = uniqueSpans.filter { crashEventId(of: $0) == nil }
        crashSpans.forEach { uploadCrash($0, options: options) }
        // A crash's answer reaches its sender through `awaitCrashUpload`, not this result.
        return liveSpans.isEmpty ? .success : exportLive(liveSpans, options: options)
    }

    /// Hands `spans` to `tracesExporter`, if one is set.
    func forwardTraces(_ spans: [SpanData]) {
        guard !spans.isEmpty, let tracesExporter = getOptions().tracesExporter else { return }
        do {
            try tracesExporter(CoralogixTraceExporterData(spans: spans))
        } catch {
            Log.e("[CoralogixExporter] tracesExporter callback threw: \(error)")
        }
    }

    /// The wrapper's `beforeSend` every event of a hybrid app goes through; nil in a native app, and
    /// in a hybrid app that set none.
    private func hybridBeforeSend(_ options: CoralogixExporterOptions) -> (([[String: Any]]) -> Void)? {
        CoralogixRum.mobileSDK.sdkFramework.isNative ? nil : options.beforeSendCallBack
    }

    /// Encodes the crash here, so beforeSend sees the same state as before, and sends it on
    /// `storedCrashUploadQueue`. With a hybrid `beforeSend` the crash is handed to it instead, and
    /// sent when it comes back (`sendBeforeSendData`).
    private func uploadCrash(_ span: SpanData, options: CoralogixExporterOptions) {
        guard let id = crashEventId(of: span) else { return }
        let spanId = Helper.getTraceAndSpanId(otel: span).spanId
        let encoded = autoreleasepool { encodeSpans(spans: [span]) }
        if let callback = hybridBeforeSend(options), !encoded.isEmpty {
            // Both before the callback: its answer can come back before it returns.
            rememberHandedCrash(id, spanId: spanId)
            rememberErrorOnlyModes(of: encoded)
            callback(encoded.deepCopy())
            return
        }
        // Nothing encoded means the native beforeSend dropped it or it could not be encoded.
        // With a beforeSend set, an encode failure is also labelled `.policyDropped`, so that
        // label is not proof the customer dropped it; the purge is the same either way.
        sendOrHoldStoredCrash(encoded, id: id, spanId: spanId,
                              ifNothingIsLeft: options.beforeSend != nil ? .policyDropped : .rejected)
    }

    /// A crash of a session held until an error is its trigger, decided after beforeSend like any
    /// other event's. One beforeSend took out of error severity triggers nothing, and is held with
    /// its session's events (`routeStoredCrash`): that copy is the crash's from then on, so its
    /// file goes as a delivered crash's does. Its kept-back `tracesExporter` span is forwarded
    /// only if it is sent now.
    private func sendOrHoldStoredCrash(_ encoded: [[String: Any]], id: String, spanId: String,
                                       ifNothingIsLeft unsent: CrashUploadOutcome) {
        let route = routeStoredCrash(encoded)
        settleStoredCrashTrace(spanId: spanId, sent: route.sendsAnything)
        switch route {
        case .send(let events):
            sendStoredCrash(events, id: id, ifNothingIsLeft: unsent)
        case .held:
            recordCrashOutcome(CrashUploadAnswer(outcome: .delivered), ids: [id])
        case .dropped:
            recordCrashOutcome(CrashUploadAnswer(outcome: .rejected), ids: [id])
        }
    }

    /// Sends an encoded stored crash on `storedCrashUploadQueue` and records the answer. With
    /// nothing left to send, a `beforeSend` dropped it or it could not be encoded: `unsent` is
    /// recorded. Both are final, as a failed rebuild fails the same way on every launch.
    private func sendStoredCrash(_ encoded: [[String: Any]], id: String, ifNothingIsLeft unsent: CrashUploadOutcome) {
        guard !encoded.isEmpty else {
            if unsent == .rejected {
                Log.e("[CoralogixExporter] stored crash \(id) could not be encoded — dropped")
            }
            recordCrashOutcome(CrashUploadAnswer(outcome: unsent), ids: [id])
            return
        }
        let uploader = spanUploader
        let endPoint = self.endPoint
        // Strong self: a weak capture lost to a re-init would never answer the waiter, which
        // would then sit out its whole timeout.
        storedCrashUploadQueue.async {
            // Queued uploads can run after shutdown retires this exporter; the crash stays stored.
            let result = self.isRetired
                ? .notAttempted
                : uploader.upload(encoded, endPoint: endPoint, kind: .storedCrash)
            // Settles the crash; its session's drain starts once the crash is finished with,
            // and the launch's crash pass is over.
            self.recordCrashOutcome(CrashUploadAnswer(result), ids: [id])
        }
    }

    /// Blocks until every stored-crash upload queued so far has been answered.
    func waitForStoredCrashUploads() {
        storedCrashUploadQueue.sync {}
    }

    /// Holds stored-crash uploads queued after this call until `release` is signalled. Tests only.
    func holdStoredCrashUploads(until release: DispatchSemaphore) {
        storedCrashUploadQueue.async { release.wait() }
    }

    private func exportLive(_ spans: [SpanData], options: CoralogixExporterOptions) -> SpanExporterResultCode {
        let cxSpansDictionary = autoreleasepool {
            encodeSpans(spans: spans)
        }
        Log.d("[CoralogixExporter] encodeSpans: \(spans.count) in, \(cxSpansDictionary.count) encoded")
        releaseErrorOnlyTraces(droppedFrom: spans, encoded: cxSpansDictionary)
        if cxSpansDictionary.isEmpty {
            return .success
        }

        guard let callback = hybridBeforeSend(options) else {
            return uploadLive(routeErrorOnly(cxSpansDictionary)).resultCode
        }
        // Nothing is uploaded that the wrapper's beforeSend did not hand back.
        rememberErrorOnlyModes(of: cxSpansDictionary)
        recordHandedTraceBatch(cxSpansDictionary)
        callback(cxSpansDictionary.deepCopy())
        return .success
    }

    /// The `cx_rum` of an encoded event.
    static func cxRum(of event: [String: Any]) -> [String: Any]? {
        (event[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any]
    }

    public func flush(explicitTimeout: TimeInterval?) -> SpanExporterResultCode {
        return .success
    }
    
    public func shutdown(explicitTimeout: TimeInterval?) {
        retiredLock.lock()
        let repeated = hasShutDown
        hasShutDown = true
        retiredLock.unlock()
        guard !repeated else { return }
        shutdownErrorOnly()
        self.sessionManager.shutdown()
        self.viewManager.shutdown()
    }
    
    func encodeSpans(spans: [SpanData]) -> [[String: Any]] {
        var encodedSpans: [[String: Any]] = []
        let group = DispatchGroup()
        group.enter()
        spanProcessingQueue.async(flags: .barrier) { [weak self] in
            defer { group.leave() }
            guard let self = self else { return }
            encodedSpans = spans.compactMap { [weak self] span in
                return self?.spanDatatoCxSpan(otelSpan: span)
            }
        }
        group.wait()
        return encodedSpans
    }
 
    private func spanDatatoCxSpan(otelSpan: SpanData) -> [String: Any]? {
        guard otelSpan.spanId.isValid, !otelSpan.attributes.isEmpty else {
            Log.e("Invalid otelSpan: \(otelSpan)")
            return nil
        }
        
        let options = getOptions()
        // A recovered crash reports the app version it crashed under, not this launch's.
        let crashedApp = { (key: Keys) in otelSpan.attributes[key.rawValue]?.description }
        let metadata = VersionMetadata(appName: crashedApp(.crashedAppName) ?? options.application,
                                       appVersion: crashedApp(.crashedAppVersion) ?? options.version)
        
        // CxSpan init can fail if session attributes are missing
        guard let cxSpan = CxSpan(otel: otelSpan,
                                  versionMetadata: metadata,
                                  sessionManager: self.sessionManager,
                                  networkManager: self.networkManager,
                                  viewManager: self.viewManager,
                                  metricsManager: self.metricsManager,
                                  options: options) else {
            return nil  // Span will be filtered out by compactMap
        }
        
        return cxSpan.getDictionary()
    }
    
    private func isMatchesRegexPattern(string: String, regexs: [String]) -> Bool {
        let range = NSRange(string.startIndex..., in: string)
        for pattern in regexs {
            do {
                let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
                if regex.firstMatch(in: string, options: [], range: range) != nil {
                    return true
                }
            } catch {
                Log.w("Invalid regex pattern: \(pattern) — Error: \(error)")
            }
        }
        return false
    }
    
    /// Returns the string value of `key` on `span`, supporting both `AttributeValue` and raw
    /// `String` encodings. Returns nil when the attribute is absent or stored as another type.
    func attributeStringValue(forKey key: String, span: SpanDataProtocol) -> String? {
        let attributes = span.getAttributes()
        if let attrValue = attributes?[key] as? AttributeValue {
            return attrValue.description
        }
        if let rawString = attributes?[key] as? String {
            return rawString
        }
        return nil
    }

    /// Returns `true` if the span should proceed past the per-session sampling filter.
    /// When the span's own `is_session_sampled_in` stamp is true, every span passes. When it is
    /// false, only spans whose `event_type` matches an opt-in entry in `options.excludeFromSampling`
    /// pass, plus the SDK's own `internal` events when that list is
    /// non-empty. Spans missing an `event_type` attribute are dropped when stamped sampled-out.
    /// Internal (rather than private per the ticket) so unit tests can exercise it directly.
    internal func passesSessionSampling(_ span: SpanDataProtocol) -> Bool {
        // A session held until an error passes everything, excluded types included: what is sent
        // is decided after beforeSend (`routeErrorOnly`). The bus reports it as not kept, so replay
        // records nothing in it and its init would announce a recording that does not exist.
        if isErrorOnly(span) {
            return attributeStringValue(forKey: Keys.internalEventName.rawValue, span: span) != Keys.sessionReplayInit.rawValue
        }

        // The sampling decision belongs to the session the span was created in, not the live one.
        // Read the per-span stamp SessionManager burns at creation rather than the live
        // `currentSessionSampledIn` flag: a span created in a sampled-in session but exported
        // after a rotation to a sampled-out session must still be kept. A missing stamp (older
        // spans) defaults to sampled-in so nothing is dropped by omission.
        let sampledIn = attributeStringValue(forKey: Keys.spanSessionSampledIn.rawValue, span: span).map { $0 == "true" } ?? true
        if sampledIn { return true }

        guard let eventType = attributeStringValue(forKey: Keys.eventType.rawValue, span: span) else {
            return false
        }

        let excludeFromSampling = getOptions().excludeFromSampling

        // Matches the browser SDK: with nothing excluded a sampled-out session exports nothing at
        // all, its own init included — otherwise those arrive as snapshot
        // events and the session shows up in session lists. Once anything is excluded the session
        // is reporting anyway, so the SDK's own events go with it.
        //
        // This keys on the event type alone and is deliberately not defended against forgery:
        // `CoralogixCustomSpan.setAttribute` accepts any key, so a caller can stamp `internal` on
        // their own span and have it bypass their own sample rate. That follows the SDK's standing
        // position that semantic fields are the caller's responsibility while identity and counters
        // are defended — the only cost here is the caller's own sampling savings, on their own data.
        // Requiring an SDK-private marker alongside the type would close it if that ever changes.
        if eventType == CoralogixEventType.internalKey.rawValue {
            return !excludeFromSampling.isEmpty
        }

        return excludeFromSampling.contains { $0.eventType.rawValue == eventType }
    }

    /// Returns `false` for a `network-request` span reported while network instrumentation is off.
    ///
    /// With the option off the native swizzles are never installed, so this only fires for spans a
    /// hybrid wrapper reports through `setNetworkRequestContext` — that bridge is gated on
    /// `isInitialized` alone and never consults the instrumentations map. The sampling filter cannot
    /// catch them either: the session may be sampled in, so they are stamped sampled-in and pass.
    internal func reportsNetworkEvents(_ span: SpanDataProtocol) -> Bool {
        let eventType = attributeStringValue(forKey: Keys.eventType.rawValue, span: span)
        guard eventType == CoralogixEventType.networkRequest.rawValue else { return true }
        return getOptions().shouldInitInstrumentation(instrumentation: .network)
    }

    internal func shouldRemoveSpan(span: SpanDataProtocol) -> Bool {
        // if the closure returns true, the element stays in the result.
        guard let url = attributeStringValue(forKey: SemanticAttributes.httpUrl.rawValue, span: span) else {
            return true
        }

        if !Global.containsMonitoredPath(url) {
            return !Global.isURLIgnored(url, ignoreUrls: getOptions().ignoreUrls)
        }
        return false
    }

    /// `http.target` is masked too: the hybrid bridge fills it from the reported fragments,
    /// which can carry the query.
    internal static func maskingUrls(in span: SpanData, masker: UrlMasker.Masker) -> SpanData {
        var attributes = span.attributes
        var changed = false
        for key in [SemanticAttributes.httpUrl.rawValue, SemanticAttributes.httpTarget.rawValue] {
            guard case .string(let value)? = attributes[key] else { continue }
            let masked = masker.mask(value)
            if masked != value {
                attributes[key] = .string(masked)
                changed = true
            }
        }
        // Hybrid stack frames carry script URLs in `fileName`.
        if case .string(let json)? = attributes[Keys.stackTrace.rawValue] {
            let masked = masker.maskStackTrace(json)
            if masked != json {
                attributes[Keys.stackTrace.rawValue] = masked.map { .string($0) }
                changed = true
            }
        }
        // A URLSession error's userInfo carries the failing URL, under keys that vary and can nest,
        // so the URLs inside every string are masked.
        if case .string(let json)? = attributes[Keys.userInfo.rawValue] {
            let masked = masker.maskUserInfo(json)
            if masked != json {
                attributes[Keys.userInfo.rawValue] = masked.map { .string($0) }
                changed = true
            }
        }
        // An error or crash message often repeats the URL that failed; only the URLs in it change.
        // `reportError(message:)` reports as an error-severity log, so its message is covered too.
        var messageKeys = [Keys.errorMessage.rawValue]
        if attributes[Keys.eventType.rawValue]?.description == CoralogixEventType.log.rawValue,
           let severity = attributes[Keys.severity.rawValue].flatMap({ Int($0.description) }),
           severity >= CoralogixLogSeverity.error.rawValue {
            messageKeys.append(Keys.message.rawValue)
        }
        for key in messageKeys {
            guard case .string(let message)? = attributes[key] else { continue }
            let masked = masker.maskText(message)
            if masked != message {
                attributes[key] = .string(masked)
                changed = true
            }
        }
        guard changed else { return span }
        var span = span
        span.settingAttributes(attributes)
        return span
    }

    internal func shouldFilterIgnoreError(span: SpanDataProtocol) -> Bool {
        // if the closure returns true, the element stays in the result.
        guard let message = attributeStringValue(forKey: Keys.errorMessage.rawValue, span: span) else {
            return true
        }
        
        guard let ignoreErrors = getOptions().ignoreErrors, !ignoreErrors.isEmpty else { return true }
        // The type is tried as well as the message, so a pattern naming the error type (or a
        // crash's signal) drops it.
        let errorType = attributeStringValue(forKey: Keys.errorType.rawValue, span: span)
        let candidates = [message] + [errorType].compactMap { $0 }.filter { !$0.isEmpty }
        return !candidates.contains { candidate in
            ignoreErrors.contains(candidate) || self.isMatchesRegexPattern(string: candidate, regexs: ignoreErrors)
        }
    }
}
