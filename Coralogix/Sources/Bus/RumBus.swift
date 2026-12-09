//
//  RumBus.swift
//
//  The two-way channel the session-replay wrapper subscribes to. One serial queue carries every
//  delivery in both directions, in publish order; publishers never wait. Reached only through
//  `@_spi(RumBus) import Coralogix`.

import Foundation

/// A scalar value of a `ReplaySettings` entry (string | number | boolean | null).
@_spi(RumBus) public enum RumBusScalar: Sendable, Equatable { case string(String), number(Double), bool(Bool), null }

/// Whether recording really started or stopped (`RecordingStateChanged`).
@_spi(RumBus) public enum RumBusRecordingState: String, Sendable, Equatable { case start, stop }

/// RUM to replay messages. `domain` is the configured Coralogix domain's base URL.
@_spi(RumBus) public enum RumToReplay: Sendable, Equatable {
    case currentState(sessionId: String, sessionStartTime: Int, kept: Bool, idle: Bool, maskTag: String,
                      publicKey: String, domain: String, proxyUrl: String?, applicationName: String,
                      /// Replay drops records past sessionStartTime + this, since RUM rolls an over-age session only when it emits. Nil: an older RUM.
                      maxSessionAgeMs: Int?)
    case sessionChanged(sessionId: String, sessionStartTime: Int, kept: Bool, idle: Bool)
    case configUpdate(publicKey: String, domain: String, proxyUrl: String?, applicationName: String)
    case shuttingDown
    /// `fatal`: a live hybrid crash report is flushing; replay drains records still waiting on an image only then, never on a routine upload.
    case flushing(fatal: Bool)
}

/// Replay to RUM messages.
@_spi(RumBus) public enum ReplayToRum: Sendable, Equatable {
    case recordingStarted(sessionId: String)
    case recordingStateChanged(sessionId: String, state: RumBusRecordingState, reason: String)
    case screenshotTaken(screenshotId: String, sessionId: String, timestamp: Int)
    case replaySettings(settings: [String: RumBusScalar])
}

/// Replay keeps this to stop listening to RUM (`cancel()`).
@_spi(RumBus) public final class RumBusSubscription: @unchecked Sendable {
    fileprivate let handler: @Sendable (RumToReplay) -> Void
    fileprivate var cancelled = false
    private weak var bus: RumBus?

    fileprivate init(_ handler: @escaping @Sendable (RumToReplay) -> Void, _ bus: RumBus) {
        self.handler = handler
        self.bus = bus
    }

    /// Nothing queued after this call is delivered.
    @_spi(RumBus) public func cancel() { bus?.cancel(self) }
}

/// The process-wide bus: it outlives RUM init, shutdown and re-init, so a subscriber hears RUM's state across them.
@_spi(RumBus) public final class RumBus: @unchecked Sendable {
    internal static let shared = RumBus()
    /// What replay is told to mark masked views with.
    internal static let maskTag = "cxMask"

    private let queue = DispatchQueue(label: "com.coralogix.rum.bus")
    private let lock = NSLock() // guards everything below; held only to enqueue, never across a handler
    private var subs: [RumBusSubscription] = []
    private var sticky: RumToReplay? // latest CurrentState, nil while RUM is not initialized
    private var rumHandler: (@Sendable (ReplayToRum) -> Void)?

    private init() {}

    /// A subscriber gets the sticky `CurrentState` first (once RUM is initialized), then every later message.
    internal func subscribe(_ handler: @escaping @Sendable (RumToReplay) -> Void) -> RumBusSubscription {
        let sub = RumBusSubscription(handler, self)
        lock.lock()
        defer { lock.unlock() }
        subs.append(sub)
        if let sticky {
            queue.async { [weak self] in self?.deliver(sticky, to: sub) }
        }
        return sub
    }

    fileprivate func cancel(_ sub: RumBusSubscription) {
        lock.lock()
        defer { lock.unlock() }
        sub.cancelled = true
        subs.removeAll { $0 === sub }
    }

    /// Replay talks to RUM; never waits. The handler installed now, if any, runs later on the bus queue,
    /// so a message published before a shutdown never reaches the SDK initialized after it.
    internal func publish(_ message: ReplayToRum) {
        lock.lock()
        let handler = rumHandler
        lock.unlock()
        guard let handler else { return }
        queue.async { handler(message) }
    }

    /// RUM installs (or removes, with nil) its receiver for replay to RUM messages.
    internal func setRumHandler(_ handler: (@Sendable (ReplayToRum) -> Void)?) {
        lock.lock()
        rumHandler = handler
        lock.unlock()
    }

    /// RUM publishes to replay and the bus keeps the sticky state current: `.currentState` replaces it,
    /// SessionChanged and ConfigUpdate update it, `.shuttingDown` clears it.
    internal func rumPublish(_ message: RumToReplay) {
        lock.lock()
        defer { lock.unlock() }
        switch (message, sticky) {
        case (.currentState, _):
            sticky = message
        case let (.sessionChanged(id, start, kept, idle), .currentState(_, _, _, _, mask, key, domain, proxy, app, maxAge)?):
            sticky = .currentState(sessionId: id, sessionStartTime: start, kept: kept, idle: idle, maskTag: mask,
                                   publicKey: key, domain: domain, proxyUrl: proxy, applicationName: app,
                                   maxSessionAgeMs: maxAge)
        case let (.configUpdate(key, domain, proxy, app), .currentState(id, start, kept, idle, mask, _, _, _, _, maxAge)?):
            sticky = .currentState(sessionId: id, sessionStartTime: start, kept: kept, idle: idle, maskTag: mask,
                                   publicKey: key, domain: domain, proxyUrl: proxy, applicationName: app,
                                   maxSessionAgeMs: maxAge)
        case (.shuttingDown, _):
            sticky = nil
        default:
            break
        }
        for sub in subs {
            queue.async { [weak self] in self?.deliver(message, to: sub) }
        }
    }

    /// Runs on the bus queue; the handler is called with no lock held.
    private func deliver(_ message: RumToReplay, to sub: RumBusSubscription) {
        lock.lock()
        let cancelled = sub.cancelled
        lock.unlock()
        if !cancelled { sub.handler(message) }
    }

    /// Test seam: returns once every delivery queued before the call has run.
    internal func drain() { queue.sync {} }
}

extension CoralogixRum {
    /// Replay listens to RUM; the subscriber hears RUM's state before and across RUM's init and shutdown.
    @_spi(RumBus) public static func subscribe(_ handler: @escaping @Sendable (RumToReplay) -> Void) -> RumBusSubscription {
        RumBus.shared.subscribe(handler)
    }

    /// Replay talks to RUM; enqueues and returns.
    @_spi(RumBus) public static func publish(_ message: ReplayToRum) {
        RumBus.shared.publish(message)
    }

    /// Test seam: returns once every delivery queued on the bus before the call has run, and RUM's handling of them.
    internal static func drainBus() {
        RumBus.shared.drain()
        replayMessageQueue.sync {}
    }
}
