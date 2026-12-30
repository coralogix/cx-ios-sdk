//
//  CoralogixRum+Bus.swift
//
//  What RUM publishes to the bus. Only the most recently initialized instance publishes: an older
//  instance that was never shut down, and any instance after its shutdown, stays silent. Checking
//  liveness and publishing are one hold of `liveInstanceLock`, so nothing follows ShuttingDown.

import Foundation

extension CoralogixRum {
    private var isLive: Bool {
        Self.liveInstanceLock.lock()
        defer { Self.liveInstanceLock.unlock() }
        return CoralogixRum.isInitialized && Self.liveInstance === self
    }

    /// Where RUM handles replay's messages, in order: making and exporting a span must never hold up the bus queue.
    internal static let replayMessageQueue = DispatchQueue(label: "com.coralogix.rum.bus.replay-messages")

    /// Starts reporting `sessionManager`'s session. The first report is the sticky CurrentState, and this
    /// instance becomes the live one in the same step, so no message can reach a subscriber before it.
    internal func attachBus(to sessionManager: SessionManager) {
        let config = busConfig
        // Installed before CurrentState goes out, so a reply to it finds the handler; the handler checks liveness itself.
        RumBus.shared.setRumHandler { [weak self] message in
            Self.replayMessageQueue.async { self?.handleReplayMessage(message) }
        }
        sessionManager.attachBus(initial: { [weak self] session in
            guard let self else { return }
            Self.liveInstanceLock.lock()
            defer { Self.liveInstanceLock.unlock() }
            Self.liveInstance = self
            RumBus.shared.rumPublish(.currentState(sessionId: session.sessionId,
                                                   sessionStartTime: Self.wholeSecondMillis(session.creationDate),
                                                   kept: session.kept,
                                                   idle: session.idle,
                                                   maskTag: RumBus.maskTag,
                                                   publicKey: config.publicKey,
                                                   domain: config.domain,
                                                   proxyUrl: config.proxyUrl,
                                                   applicationName: config.applicationName,
                                                   maxSessionAgeMs: Int(SessionManager.maxSessionAge * 1000)))
        }, changed: { [weak self] session in
            self?.publishToBus(.sessionChanged(sessionId: session.sessionId,
                                               sessionStartTime: Self.wholeSecondMillis(session.creationDate),
                                               kept: session.kept,
                                               idle: session.idle))
        })
    }

    /// Announces ShuttingDown and silences the bus. RUM is down for the whole process once any instance shuts
    /// down (`isInitialized` is process-wide), so the live instance, whichever it is, is told to stop too.
    internal func shutDownBus() {
        RumBus.shared.setRumHandler(nil)
        sessionManager?.detachBus()
        Self.liveInstanceLock.lock()
        let live = Self.liveInstance
        Self.liveInstanceLock.unlock()
        if live !== self { live?.sessionManager?.detachBus() }
        Self.liveInstanceLock.lock()
        defer { Self.liveInstanceLock.unlock() }
        guard Self.liveInstance != nil else { return }
        RumBus.shared.rumPublish(.shuttingDown)
        Self.liveInstance = nil
    }

    /// Enqueues `message` for subscribers when this is the live instance. Never waits on a subscriber.
    internal func publishToBus(_ message: RumToReplay) {
        Self.liveInstanceLock.lock()
        defer { Self.liveInstanceLock.unlock() }
        guard CoralogixRum.isInitialized, Self.liveInstance === self else { return }
        RumBus.shared.rumPublish(message)
    }

    /// Announces new upload values: the application name is the only one the app can change after init.
    internal func publishConfigUpdateToBus() {
        let config = busConfig
        publishToBus(.configUpdate(publicKey: config.publicKey, domain: config.domain,
                                   proxyUrl: config.proxyUrl, applicationName: config.applicationName))
    }

    /// The upload values replay needs, as this instance runs with them.
    private var busConfig: (publicKey: String, domain: String, proxyUrl: String?, applicationName: String) {
        let options = self.options
        return (options?.publicKey ?? "", options?.coralogixDomain.rawValue ?? "", options?.proxyUrl, options?.application ?? "")
    }

    /// Runs on `replayMessageQueue` with no lock held. Only the live instance acts; the checks here cover a message
    /// that was queued while this instance was live and is handled after it stopped being so.
    internal func handleReplayMessage(_ message: ReplayToRum) {
        guard isLive, let sessionManager else { return }
        switch message {
        case .recordingStarted(let sessionId):
            guard sessionManager.isCurrentOrPreviousSession(sessionId) else {
                return sessionManager.markEndedRecorded(sessionId)
            }
            sessionManager.markRecorded(sessionId)
            // A late one for the previous session: its final record is already written.
            coralogixExporter?.sessionRecorder.markRecorded(sessionId)
        case .recordingStateChanged(_, let state, let reason):
            // Logged under RUM's current session whatever the message names, as the browser does.
            let event: Keys = state == .start ? .recordingStart : .recordingStop
            logInternalEvent(event.rawValue, data: reason)
        case .screenshotTaken(let screenshotId, let sessionId, let timestamp):
            guard sessionManager.isCurrentOrPreviousSession(sessionId),
                  let stamp = sessionManager.startSessionSpanAttributes(sessionId),
                  stamp.contains(where: { $0.key == Keys.spanSessionSampledIn.rawValue && $0.value?.description == String(true) })
            else { return }
            let span = makeSpan(event: .screenshot, source: nil, severity: .info,
                                startTime: Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000))
            // Exported under the message's session, which can be the previous one.
            for attribute in stamp { span.setAttribute(key: attribute.key, value: attribute.value) }
            span.setAttribute(key: Keys.screenshotId.rawValue, value: screenshotId)
            span.setAttribute(key: Keys.isManual.rawValue, value: String(true))
            span.end()
        case .replaySettings(let settings):
            // Sampling and error-only holds are the exporter's call (`passesSessionSampling`), as for init.
            logInternalEvent(Keys.sessionReplayInit.rawValue, data: settings.mapValues(Self.jsonValue))
        }
    }

    /// One internal event, severity info, whose `internal_context` is `{"event": name, "data": data}`.
    private func logInternalEvent(_ name: String, data: Any) {
        let span = makeSpan(event: .internalKey, source: nil, severity: .info)
        span.setAttribute(key: Keys.internalEventName.rawValue, value: name)
        span.setAttribute(key: Keys.internalEventData.rawValue, value: Self.json(data))
        span.end()
    }

    private static func jsonValue(_ value: RumBusScalar) -> Any {
        switch value {
        case .string(let string): return string
        case .number(let number): return number.isFinite ? number : NSNull() // JSON has no NaN or infinity
        case .bool(let bool): return bool
        case .null: return NSNull()
        }
    }

    /// `data` as JSON; a bare string becomes a JSON string.
    private static func json(_ data: Any) -> String {
        let encoded = try? JSONSerialization.data(withJSONObject: data, options: .fragmentsAllowed)
        return encoded.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// RUM's events report the creation time in whole seconds; the player looks replays up by that value.
    private static func wholeSecondMillis(_ seconds: TimeInterval) -> Int {
        Int(seconds) * 1000
    }
}
