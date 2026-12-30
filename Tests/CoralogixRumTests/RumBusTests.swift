//
//  RumBusTests.swift
//
//  The RUM bus: the two-way, fire-and-forget channel the session-replay wrapper subscribes to.
//  RUM publishes its side here (sticky CurrentState, SessionChanged, ConfigUpdate, ShuttingDown,
//  Flushing); replay's side (`publish`) is accepted and, with no RUM handler installed, dropped.
//
//  SANCTIONED SYMBOLS (the implementation may create exactly these; tests use nothing else new):
//
//  In module `Coralogix`, each declared `@_spi(RumBus) public` (never plain `public`), cases,
//  labels and shapes exactly as below:
//    enum RumBusScalar: Sendable, Equatable { case string(String), number(Double), bool(Bool), null }
//    enum RumBusRecordingState: String, Sendable, Equatable { case start, stop }
//    enum RumToReplay: Sendable, Equatable {
//        case currentState(sessionId: String, sessionStartTime: Int, kept: Bool, idle: Bool, maskTag: String,
//                          publicKey: String, domain: String, proxyUrl: String?, applicationName: String,
//                          maxSessionAgeMs: Int?)   // RUM always fills it; nil models an older RUM
//        case sessionChanged(sessionId: String, sessionStartTime: Int, kept: Bool, idle: Bool)
//        case configUpdate(publicKey: String, domain: String, proxyUrl: String?, applicationName: String)
//        case shuttingDown
//        case flushing(fatal: Bool) }
//    enum ReplayToRum: Sendable, Equatable {
//        case recordingStarted(sessionId: String)
//        case recordingStateChanged(sessionId: String, state: RumBusRecordingState, reason: String)
//        case screenshotTaken(screenshotId: String, sessionId: String, timestamp: Int)
//        case replaySettings(settings: [String: RumBusScalar]) }
//    final class RumBusSubscription { func cancel() }   — nothing queued after cancel() is delivered
//    final class RumBus                                  — one per process, outlives init/shutdown/re-init
//    static func CoralogixRum.subscribe(_ handler: @escaping @Sendable (RumToReplay) -> Void) -> RumBusSubscription
//    static func CoralogixRum.publish(_ message: ReplayToRum)   — enqueues and returns
//  Removed: `viewChanged`, `currentState.currentScreen`, `recordingStopped`, and `public` on
//  `CoralogixExporterOptions.coralogixDomain`, `.publicKey` and `.application` (internal again). No screen
//  or view travels on the bus, and none of these upload values is readable through the public
//  `CoralogixRum.getConfig()` (see PublicConfigTests).
//
//  Internal (not SPI, not public):
//    RumBus.rumPublish(_:), RumBus.setRumHandler(_:), RumBus.drain()
//    static func CoralogixRum.drainBus()
//        Test seam: returns once every delivery queued on the bus before the call has run.
//    var SessionManager.scheduleIdleCheck: (_ delay: TimeInterval, _ check: @escaping () -> Void) -> Void
//        Test seam for the timed idle onset. Called every time the idle check is armed, with
//        delay = (lastActivity + idle timeout) - now, in seconds; `check` runs the check. One check is
//        armed at a time: attaching the bus arms it; activity and rotations only move `lastActivity`
//        while one is armed; a check that runs before the session is idle (strict `>`, as `isIdle`)
//        re-arms; an idle session has none armed until activity or a rotation arms one again.
//        Default: a real one-shot timer that fires after `delay` on its own, without activity.
//
//  `CurrentState.maskTag` is the constant "cxMask". `sessionStartTime` is epoch milliseconds of the session's
//  creation truncated to the whole second (`Int(creationDate) * 1000`) — the value RUM's own events report as
//  `session_creation_date`, which the player looks replays up by. In CurrentState and SessionChanged alike.
//  `kept` is the session's sampling decision (`SessionManager.isSessionSampledIn`), false for a session
//  held until an error (`SessionManager.isSessionErrorOnly`). `domain` is the
//  configured `CoralogixDomain`'s raw value (its base URL), `applicationName` the options' application.
//  `ConfigUpdate` carries all four upload values and goes out only when one of them changes after init.
//  Every init sends CurrentState to every subscriber, a subscriber that already had one included.
//  The live instance is the most recently initialized one; any other instance publishes nothing, and
//  nothing is published while RUM is not initialized. Flushing goes out on every RUM flush: the app's
//  `flush()`, the batch timer's export, the background flush and the crash-report flush.
//
//  Flushing's `fatal` (`case flushing(fatal: Bool)`, with a one-line doc comment saying why replay needs it:
//  replay drains records still waiting on an image only before a crash, never on a routine upload):
//    true  ONLY for the flush a live hybrid crash report starts — `reportError(..., isCrash: true)` on either
//          hybrid overload (stack-trace or obfuscated), the React Native fatal (`source: "crash"`) included.
//          That is how both plugins report a fatal today (RN JS fatal handler; Flutter `reportError(isCrash:)`),
//          so neither plugin changes.
//    false for every other flush: the app's public `flush()` (RN's bridge `flushSpans` after a fatal included),
//          the batch timer's export, the background flush, and a stored crash/hang/JS-fatal sent on a later
//          launch (`sendStoredCrash`). Native PLCrashReporter crashes still publish nothing at crash time.
//  No new public or SPI entry point. The implementation may add ONE internal (not SPI, not public) way for
//  the hybrid crash flush to say it is fatal (an internal `flushSpans` variant or parameter); tests do not
//  call it — they go through the existing `reportError` / `flush()` / background / timer entry points.
//
//  Every test is marked RED-now (fails until the bus is reshaped) or GUARD (states a property the
//  implementation must not break). Until the reshaped types exist the file does not compile: that is
//  the RED state.
//
//  `Recorder.messages` leaves out Flushing, which the batch timer may now send at any moment; the
//  Flushing tests read `Recorder.all`.
//

import XCTest
#if canImport(UIKit)
import UIKit
#endif
@_spi(RumBus) @testable import Coralogix

final class RumBusTests: XCTestCase {

    private var subscriptions: [RumBusSubscription] = []

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
        // The bus is process-wide: an instance another test left running would leave its sticky
        // state behind. One init + shutdown leaves the bus with no sticky state.
        CoralogixRum(options: Self.options()).shutdown()
        CoralogixRum.drainBus()
    }

    override func tearDown() {
        subscriptions.forEach { $0.cancel() }
        subscriptions = []
        CoralogixRum.isInitialized = false
        super.tearDown()
    }

    // MARK: - CurrentState (sticky, first)

    /// RED-now. A subscriber after init gets the live session's CurrentState first, with the upload config.
    func testSubscribeAfterInit_firstMessageIsCurrentStateOfTheLiveSession() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }

        let rec = subscribe()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.count, 1, "exactly the sticky CurrentState: \(rec.messages)")
        guard case let .currentState(id, start, kept, idle, maskTag, key, domain, proxy, app, _)? = rec.messages.first else {
            return XCTFail("first message must be CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(id, sm.currentSessionId)
        XCTAssertFalse(id.isEmpty)
        Self.assertStartTime(start, of: sm)
        XCTAssertTrue(kept, "sample rate 100: the session is kept")
        XCTAssertFalse(idle)
        XCTAssertEqual(maskTag, "cxMask")
        XCTAssertEqual(key, "test-key")
        XCTAssertEqual(domain, CoralogixDomain.US2.rawValue, "the domain's base URL")
        XCTAssertNil(proxy, "no proxy configured")
        XCTAssertEqual(app, "TestApp")
    }

    /// C-BUS-5. Every CurrentState carries RUM's max session age (1 h in ms): on init, and on the sticky one a
    /// late subscriber gets after SessionChanged and ConfigUpdate merged into it.
    func testCurrentState_carriesMaxSessionAge_alsoAfterStickyMerges() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribe()
        CoralogixRum.drainBus()
        guard case let .currentState(_, _, _, _, _, _, _, _, _, maxAge)? = rec.messages.first else {
            return XCTFail("first message must be CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(maxAge, 3_600_000)

        rum.createNewSession()
        rum.setApplicationContext(application: "Renamed", version: "2.0")
        let late = subscribe()
        CoralogixRum.drainBus()
        guard case let .currentState(_, _, _, _, _, _, _, _, app, lateMaxAge)? = late.messages.first else {
            return XCTFail("expected CurrentState, got \(late.messages)")
        }
        XCTAssertEqual(app, "Renamed", "fixture: ConfigUpdate merged into the sticky state")
        XCTAssertEqual(lateMaxAge, 3_600_000, "the sticky merges keep the max age")
    }

    /// RED-now. A configured proxy, another domain and key reach replay as configured.
    func testCurrentState_carriesTheConfiguredProxyDomainAndKey() {
        let options = CoralogixExporterOptions(coralogixDomain: .EU2, environment: "test", application: "ProxyApp",
                                               version: "1.0", publicKey: "proxy-key",
                                               proxyUrl: "https://proxy.example.com/rum")
        let rum = CoralogixRum(options: options)
        defer { rum.shutdown() }

        let rec = subscribe()
        CoralogixRum.drainBus()

        guard case let .currentState(_, _, _, _, _, key, domain, proxy, app, _)? = rec.messages.first else {
            return XCTFail("first message must be CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(key, "proxy-key")
        XCTAssertEqual(domain, CoralogixDomain.EU2.rawValue)
        XCTAssertEqual(proxy, "https://proxy.example.com/rum")
        XCTAssertEqual(app, "ProxyApp")
    }

    /// RED-now. Replay can subscribe before RUM starts.
    func testSubscribeBeforeInit_getsNothingUntilInit_thenCurrentStateFirst() {
        let rec = subscribe()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [], "RUM is not initialized: nothing to deliver")

        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.count, 1, "init delivers CurrentState only: \(rec.messages)")
        guard case let .currentState(id, _, _, _, maskTag, key, _, _, _, _)? = rec.messages.first else {
            return XCTFail("first message after init must be CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(id, sm.currentSessionId)
        XCTAssertEqual(maskTag, "cxMask")
        XCTAssertEqual(key, "test-key")
    }

    /// RED-now (compile). Nothing reaches a subscriber while RUM is shut down; the same subscriber gets CurrentState on re-init.
    func testSubscribeAfterShutdown_getsNothing() {
        let rum = CoralogixRum(options: Self.options())
        rum.shutdown()

        let rec = subscribe()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [], "shutdown clears the sticky state")

        // Non-vacuous: the same subscriber gets CurrentState once RUM is back.
        let rum2 = CoralogixRum(options: Self.options())
        defer { rum2.shutdown() }
        CoralogixRum.drainBus()
        guard case .currentState? = rec.messages.first else {
            return XCTFail("after re-init the subscriber must get CurrentState, got \(rec.messages)")
        }
    }

    /// RED-now (compile). A late subscriber's CurrentState carries the session as it stands now: the rotated id
    /// and start time, then a sampled-out session gone idle.
    func testLateSubscriber_currentStateFollowsRotationSamplingAndIdle() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let firstId = sm.currentSessionId

        rum.createNewSession()
        XCTAssertNotEqual(sm.currentSessionId, firstId, "fixture: rotated")
        let late1 = subscribe()
        CoralogixRum.drainBus()
        XCTAssertEqual(late1.messages.count, 1, "\(late1.messages)")
        guard case let .currentState(id1, start1, kept1, idle1, _, _, _, _, _, _)? = late1.messages.first else {
            return XCTFail("expected CurrentState, got \(late1.messages)")
        }
        XCTAssertEqual(id1, sm.currentSessionId)
        Self.assertStartTime(start1, of: sm)
        XCTAssertTrue(kept1)
        XCTAssertFalse(idle1)

        sm.samplingRoller = { false }
        rum.createNewSession()
        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        arms.last?.check()
        let late2 = subscribe()
        CoralogixRum.drainBus()
        XCTAssertEqual(late2.messages.count, 1, "\(late2.messages)")
        guard case let .currentState(id2, start2, kept2, idle2, _, _, _, _, _, _)? = late2.messages.first else {
            return XCTFail("expected CurrentState, got \(late2.messages)")
        }
        XCTAssertEqual(id2, sm.currentSessionId)
        XCTAssertNotEqual(id2, id1)
        Self.assertStartTime(start2, of: sm)
        XCTAssertFalse(kept2, "the sampled-out session")
        XCTAssertTrue(idle2, "the idle onset")
    }

    /// RED-now (compile). Subscribing never rotates the session, even one past max age.
    func testSubscribe_neverRotatesTheSession() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        Self.expire(sm)
        let id = sm.currentSessionId

        let rec = subscribe()
        CoralogixRum.drainBus()

        XCTAssertEqual(sm.currentSessionId, id, "subscribing must not rotate")
        XCTAssertEqual(rec.messages.count, 1, "exactly one CurrentState: \(rec.messages)")
        guard case let .currentState(sid, _, _, _, _, _, _, _, _, _)? = rec.messages.first else {
            return XCTFail("expected CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(sid, id)
    }

    // MARK: - ConfigUpdate

    /// RED-now. A new application name after init publishes one ConfigUpdate with all four values, and a
    /// late subscriber's CurrentState carries the new name.
    func testSetApplicationContext_newName_publishesOneConfigUpdate() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        rum.setApplicationContext(application: "Renamed", version: "2.0")
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages, [.configUpdate(publicKey: "test-key", domain: CoralogixDomain.US2.rawValue,
                                                    proxyUrl: nil, applicationName: "Renamed")])

        let late = subscribe()
        CoralogixRum.drainBus()
        guard case let .currentState(_, _, _, _, _, key, _, _, app, _)? = late.messages.first else {
            return XCTFail("expected CurrentState, got \(late.messages)")
        }
        XCTAssertEqual(app, "Renamed", "the sticky state follows the change")
        XCTAssertEqual(key, "test-key")
    }

    /// RED-now (the non-vacuous half: a real change publishes). A call that changes none of the four values
    /// (only the version) publishes nothing.
    func testSetApplicationContext_sameName_publishesNothing() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        rum.setApplicationContext(application: "TestApp", version: "9.9.9")
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [], "the application name did not change")

        rum.setApplicationContext(application: "Other", version: "9.9.9")
        rum.setApplicationContext(application: "Other", version: "10.0")
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [.configUpdate(publicKey: "test-key", domain: CoralogixDomain.US2.rawValue,
                                                    proxyUrl: nil, applicationName: "Other")],
                       "one change, one ConfigUpdate")
    }

    // MARK: - SessionChanged

    /// RED-now (compile). A session reset publishes one SessionChanged.
    func testCreateNewSession_publishesOneSessionChangedForTheNewSession() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        let oldId = sm.currentSessionId

        rum.createNewSession()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.count, 1, "one rotation, one SessionChanged: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: false)
        XCTAssertNotEqual(sm.currentSessionId, oldId)
    }

    /// RED-now (compile). RUM's own max-age rotation publishes.
    func testMaxAgeExpiry_publishesSessionChangedWhenRumRotates() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        let oldId = sm.currentSessionId
        Self.expire(sm)

        _ = sm.getSessionMetadata() // RUM's rotating read
        CoralogixRum.drainBus()

        XCTAssertNotEqual(sm.currentSessionId, oldId, "fixture: the expired session rotated")
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: false)
    }

    /// RED-now (compile). Sampled-out sessions publish too, with kept = the session's roll.
    func testSampling_keptFollowsEachSessionsRoll() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(sampleRate: 0), sessionManager: sm)
        defer { rum.shutdown() }
        let rec = subscribe()
        CoralogixRum.drainBus()
        guard case let .currentState(_, _, kept, _, _, _, _, _, _, _)? = rec.messages.first else {
            return XCTFail("first message must be CurrentState, got \(rec.messages)")
        }
        XCTAssertFalse(kept, "sample rate 0: the first session is sampled out")
        XCTAssertFalse(sm.isSessionSampledIn)
        rec.clear()

        sm.samplingRoller = { true }
        rum.createNewSession()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: false)
        rec.clear()

        sm.samplingRoller = { false }
        rum.createNewSession()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "a sampled-out rotation still publishes: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: false, idle: false)
    }

    /// GUARD. A session held until an error may never be sent: kept is false, sampled in or out.
    func testSessionHeldUntilAnError_isNotKept() {
        for (rate, always, enable) in [(0, true, false), (100, false, true)] {
            let sm = Self.sessionManager()
            let rum = CoralogixRum(options: Self.options(sampleRate: rate, alwaysTrackSessionsWithErrors: always,
                                                         onlyWithErrorConfig: SessionWithErrorConfig(enable: enable)),
                                   sessionManager: sm)
            let rec = subscribe()
            CoralogixRum.drainBus()
            guard case let .currentState(_, _, kept, _, _, _, _, _, _, _)? = rec.messages.first else {
                rum.shutdown()
                return XCTFail("first message must be CurrentState, got \(rec.messages)")
            }
            XCTAssertTrue(sm.isSessionErrorOnly, "fixture: rate \(rate) holds the session")
            XCTAssertFalse(kept, "rate \(rate): a held session is not kept")
            rum.shutdown()
            CoralogixRum.drainBus()
        }
    }

    /// RED-now (compile). Idle is lazy in RUM, so a timed check publishes `idle: true` with no further
    /// activity, same session id.
    func testIdleOnsetByTimer_publishesIdleTrueWithoutFurtherActivity() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        let id = sm.currentSessionId

        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        guard let check = arms.last?.check else { return XCTFail("activity must arm the idle check") }
        check()
        CoralogixRum.drainBus()

        XCTAssertEqual(sm.currentSessionId, id, "idle onset does not rotate")
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: true)
    }

    /// RED-now. One idle timer at a time (no parked timer per tap): while a check is armed, activity and
    /// rotations arm no other one. A check that runs early re-arms once, at lastActivity + timeout; an idle
    /// session has none armed until activity (which starts a new session) arms one again.
    func testIdleCheck_oneArmedAtATime() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        XCTAssertEqual(arms.count, 1, "attaching the bus arms one check")
        XCTAssertEqual(arms.last?.delay ?? -1, 15 * 60, accuracy: 2)

        for _ in 0..<50 { sm.updateActivityTime() }
        rum.createNewSession()
        XCTAssertEqual(arms.count, 1, "taps and rotations arm no second check while one is armed")

        sm.lastActivity = Date().addingTimeInterval(-60)
        arms.last?.check()
        XCTAssertEqual(arms.count, 2, "a check that runs early re-arms once")
        XCTAssertEqual(arms.last?.delay ?? -1, 15 * 60 - 60, accuracy: 2, "armed at lastActivity + timeout")
        sm.updateActivityTime()
        XCTAssertEqual(arms.count, 2)

        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        arms.last?.check()
        XCTAssertEqual(arms.count, 2, "an idle session arms nothing")

        sm.updateActivityTime() // resume: a new session
        XCTAssertEqual(arms.count, 3, "activity after idle arms the check again")
        XCTAssertEqual(arms.last?.delay ?? -1, 15 * 60, accuracy: 2)
        sm.updateActivityTime()
        XCTAssertEqual(arms.count, 3)
    }

    /// RED-now (compile). A check that runs before the session is idle publishes nothing and re-arms.
    func testIdleCheckRunningEarly_publishesNothing_andReArms() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        sm.lastActivity = Date().addingTimeInterval(-60)
        let before = arms.count

        arms.last?.check()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages, [], "not idle yet: nothing changed")
        XCTAssertEqual(arms.count, before + 1, "an early check re-arms")
        XCTAssertEqual(arms.last?.delay ?? -1, 15 * 60 - 60, accuracy: 2)
    }

    /// A rotation with no activity (max age reached while idle) starts a session that stays not idle for a
    /// full idle timeout from the rotation, as on Android, instead of flapping straight back to idle.
    func testRotationWhileIdle_staysNotIdleForAFullTimeoutFromTheRotation() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        sm.lastActivity = Date().addingTimeInterval(-(61 * 60))
        arms.last?.check()
        Self.expire(sm)

        _ = rum.getSessionId // RUM's own read rotates past max age
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 2, "idle, then the new session: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.last, sm: sm, kept: true, idle: false)
        XCTAssertFalse(sm.isIdle, "export agrees with the bus: the new session's events are sent")
        XCTAssertEqual(arms.last?.delay ?? -1, 15 * 60, accuracy: 2, "armed a full timeout from the rotation")

        arms.last?.check()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 2, "no flap back to idle: \(rec.messages)")
    }

    /// The same when the idle check is late (timers paused while suspended): the session is over the idle
    /// timeout but not yet reported idle when a max-age rotation starts the next one.
    func testRotationBeforeALateIdleCheck_doesNotFlapToIdle() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        sm.lastActivity = Date().addingTimeInterval(-(61 * 60))
        Self.expire(sm)

        _ = rum.getSessionId // rotates past max age before the armed check has run
        XCTAssertFalse(sm.isIdle, "export agrees with the bus: the new session's events are sent")
        arms.last?.check() // the late check
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.count, 1, "only the new session, no flap to idle: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.last, sm: sm, kept: true, idle: false)
        XCTAssertEqual(arms.last?.delay ?? -1, 15 * 60, accuracy: 2, "re-armed a full timeout from the rotation")
    }

    /// RED-now (compile). Activity after idle starts a new session — one SessionChanged, idle false.
    func testResumeAfterIdle_publishesOneSessionChangedForTheNewSession() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        let idleId = sm.currentSessionId
        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        arms.last?.check()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "idle onset published first: \(rec.messages)")
        rec.clear()

        sm.updateActivityTime()
        CoralogixRum.drainBus()

        XCTAssertNotEqual(sm.currentSessionId, idleId, "fixture: resume rotated")
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: false)
    }

    /// RED-now (compile). A new session starts not idle whatever started it: an explicit new session and a
    /// max-age rotation of an idle session both publish idle false, and a late subscriber's CurrentState agrees.
    func testNewSessionFromAnIdleSession_alwaysStartsNotIdle() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        arms.last?.check()
        CoralogixRum.drainBus()
        Self.assertSessionChanged(rec.messages.last, sm: sm, kept: true, idle: true)
        rec.clear()

        rum.createNewSession()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: false)
        rec.clear()

        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        arms.last?.check()
        Self.expire(sm)
        _ = sm.getSessionMetadata() // RUM's rotating read
        CoralogixRum.drainBus()
        Self.assertSessionChanged(rec.messages.last, sm: sm, kept: true, idle: false)

        let late = subscribe()
        CoralogixRum.drainBus()
        guard case let .currentState(id, _, _, idle, _, _, _, _, _, _)? = late.messages.first else {
            return XCTFail("expected CurrentState, got \(late.messages)")
        }
        XCTAssertEqual(id, sm.currentSessionId)
        XCTAssertFalse(idle, "the new session is not idle")
    }

    /// RED-now (compile). Bus reads never rotate: an idle check on a session past max age reports that
    /// session going idle; it does not rotate it.
    func testIdleCheckOnAnExpiredSession_doesNotRotate() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        let id = sm.currentSessionId
        Self.expire(sm)
        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))

        arms.last?.check()
        CoralogixRum.drainBus()

        XCTAssertEqual(sm.currentSessionId, id, "the idle check must not rotate the session")
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        guard case let .sessionChanged(sid, _, _, idle)? = rec.messages.first else {
            return XCTFail("expected SessionChanged, got \(rec.messages)")
        }
        XCTAssertEqual(sid, id)
        XCTAssertTrue(idle)
    }

    /// The default `scheduleIdleCheck` really fires: with the idle timeout 0.5 s away when the bus attaches,
    /// the real check is armed then and `idle: true` arrives with no further activity.
    func testDefaultIdleTimer_publishesIdleOnsetOnItsOwn() {
        let sm = Self.sessionManager()
        sm.lastActivity = Date().addingTimeInterval(-(15 * 60 - 0.5))
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm) // arms the real check ~0.5 s ahead
        defer { rum.shutdown() }
        let wentIdle = expectation(description: "SessionChanged idle: true")
        wentIdle.assertForOverFulfill = false
        let rec = Recorder()
        subscriptions.append(CoralogixRum.subscribe { message in
            rec.record(message)
            if case .sessionChanged(_, _, _, true) = message { wentIdle.fulfill() }
        })

        let id = sm.currentSessionId
        wait(for: [wentIdle], timeout: 5)

        guard case let .sessionChanged(sid, _, _, idle)? = rec.messages.last else {
            return XCTFail("expected SessionChanged, got \(rec.messages)")
        }
        XCTAssertEqual(sid, id, "idle onset keeps the session")
        XCTAssertTrue(idle)
    }

    /// RED-now. No SessionChanged (and no duplicate) when nothing changed; views never reach the bus.
    func testNothingChanged_publishesNothing() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        sm.updateActivityTime() // active → active
        _ = rum.getSessionId
        _ = sm.getSessionMetadata()
        rum.setView(name: "Same")
        rum.setView(name: "Other")
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [], "no screen travels on the bus")

        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        let check = arms.last?.check
        check?()
        check?()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "idle onset is published once: \(rec.messages)")
    }

    /// RED-now (the non-vacuous half: a rotation right after does publish). Neither `setView` nor the
    /// navigation notification UIKit/SwiftUI post publishes anything: no screen travels on the bus.
    func testViewChanges_publishNothing() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        rum.setView(name: "Checkout")
        NotificationCenter.default.post(name: .cxRumNotification, object: CXView(state: .notifyOnAppear, name: "Nav"))
        rum.createNewSession()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.count, 1, "only the rotation: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm, kept: true, idle: false)
    }

    /// RED-now (compile; the non-vacuous half: the live manager does publish). Only the live session manager publishes.
    func testShutDownSessionManager_staysSilent() {
        let (rum, sm, arms) = Self.rumWithIdleArms()
        let rec = subscribe()
        rum.shutdown()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.last, .shuttingDown, "fixture: \(rec.messages)")
        rec.clear()

        sm.setupSessionMetadata()             // rotation on the shut-down manager
        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        arms.last?.check()                    // its timed idle check
        sm.updateActivityTime()               // its resume
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [], "a shut-down manager publishes nothing")

        let sm2 = Self.sessionManager()
        let rum2 = CoralogixRum(options: Self.options(), sessionManager: sm2)
        defer { rum2.shutdown() }
        CoralogixRum.drainBus()
        rec.clear()
        sm.setupSessionMetadata()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [], "the old manager stays silent while a new instance is live")

        rum2.createNewSession()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "the live manager publishes: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm2, kept: true, idle: false)
    }

    /// A replay message goes to the RUM handler installed when replay published it, not to one a
    /// re-init installed while the message waited on the bus queue.
    func testReplayMessage_reachesTheHandlerInstalledWhenItWasPublished() {
        let gate = DispatchSemaphore(value: 0)
        let blocker = CoralogixRum.subscribe { _ in gate.wait() }
        let old = Flag(), new = Flag()
        RumBus.shared.rumPublish(.flushing(fatal: false)) // holds the bus queue until the gate opens
        RumBus.shared.setRumHandler { _ in old.set() }
        RumBus.shared.publish(.recordingStarted(sessionId: "S"))
        RumBus.shared.setRumHandler { _ in new.set() }
        gate.signal()
        RumBus.shared.drain()
        blocker.cancel()
        RumBus.shared.setRumHandler(nil)

        XCTAssertTrue(old.value)
        XCTAssertFalse(new.value)
    }

    /// RED-now (compile; the non-vacuous half: the newest instance does publish). The live instance is
    /// the most recently initialized one; an older instance that was never shut down publishes nothing.
    /// This is also what isolates these tests from instances other test classes leave running: `setUp`'s
    /// init makes every such leftover older than the instance each test creates.
    func testOlderNeverShutDownInstance_staysSilent() {
        let sm1 = Self.sessionManager()
        let rum1 = CoralogixRum(options: Self.options(), sessionManager: sm1)
        CoralogixRum.isInitialized = false // forces a second live instance (otherwise unreachable) so the bus's live-instance check stays covered
        let sm2 = Self.sessionManager()
        let rum2 = CoralogixRum(options: Self.options(), sessionManager: sm2)
        let rec = subscribeAndSkipCurrentState()
        defer {
            subscriptions.forEach { $0.cancel() }
            rum2.shutdown()
            rum1.shutdown()
        }

        sm1.setupSessionMetadata()   // rotation on the older manager
        rum1.createNewSession()
        rum1.setApplicationContext(application: "Old", version: "1")
        rum1.flush()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.all, [], "the older instance publishes nothing")

        rum2.createNewSession()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.count, 1, "one SessionChanged: \(rec.messages)")
        Self.assertSessionChanged(rec.messages.first, sm: sm2, kept: true, idle: false)
    }

    /// RED-now. A newer init while an older instance still runs gives an existing subscriber exactly one
    /// CurrentState for the new instance, and no ShuttingDown.
    func testNewerInitOverARunningInstance_givesExistingSubscriberOneCurrentState() {
        let rum1 = CoralogixRum(options: Self.options())
        let rec = subscribeAndSkipCurrentState()
        CoralogixRum.isInitialized = false // forces a second live instance (otherwise unreachable) so the bus's live-instance check stays covered
        let sm2 = Self.sessionManager()
        let rum2 = CoralogixRum(options: Self.options(application: "SecondApp"), sessionManager: sm2)
        defer {
            subscriptions.forEach { $0.cancel() }
            rum2.shutdown()
            rum1.shutdown()
        }
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        guard case let .currentState(id, _, _, _, _, _, _, _, app, _)? = rec.messages.first else {
            return XCTFail("every init sends CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(id, sm2.currentSessionId)
        XCTAssertEqual(app, "SecondApp")
    }

    /// RED-now (compile; fixture half: ShuttingDown) + GUARD (nothing after it). Nothing is published while RUM
    /// is not initialized.
    func testNothingPublishedWhileNotInitialized() {
        let rec = subscribe() // setUp left RUM shut down
        let rum = CoralogixRum(options: Self.options())
        rum.shutdown()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages.last, .shuttingDown, "fixture: \(rec.messages)")
        rec.clear()

        rum.flush()
        rum.setApplicationContext(application: "AfterShutdown", version: "1")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        rum.createNewSession()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.all, [], "no Flushing, ConfigUpdate or SessionChanged while RUM is down")
    }

    // MARK: - ShuttingDown, Flushing

    /// RED-now (compile). ShuttingDown once, nothing from the teardown, sticky cleared.
    func testShutdown_publishesShuttingDownOnce_andClearsTheStickyState() {
        let rum = CoralogixRum(options: Self.options())
        let rec = subscribeAndSkipCurrentState()

        rum.shutdown()
        rum.shutdown()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.messages, [.shuttingDown], "one ShuttingDown and nothing else (no blanked-session SessionChanged)")

        let late = subscribe()
        CoralogixRum.drainBus()
        XCTAssertEqual(late.all, [])
    }

    /// RED-now (compile). The app's own flush() publishes Flushing, not fatal: an app flush is a routine upload.
    func testFlushing_onAppFlush_isNotFatal() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        rum.flush()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.all, [.flushing(fatal: false)])
    }

    /// RED-now (compile). RUM's background flush publishes Flushing, at once (not on the batch timer's next
    /// tick), not fatal.
    func testFlushing_onBackgroundFlush_isNotFatal() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        CoralogixRum.drainBus()

        XCTAssertTrue(rec.all.contains(.flushing(fatal: false)), "the background flush is a RUM flush: \(rec.all)")
        XCTAssertFalse(rec.all.contains(.flushing(fatal: true)), "and never a fatal one: \(rec.all)")
    }

    /// RED-now. The live crash-report flush (a hybrid crash report flushes the batch queue before the process
    /// may die) publishes a fatal Flushing, at once.
    func testFlushing_onCrashReportFlush_isFatal() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        rum.reportError(message: "boom", stackTrace: [], errorType: "Fatal", isCrash: true)
        CoralogixRum.drainBus()

        XCTAssertTrue(rec.all.contains(.flushing(fatal: true)), "the live crash-report flush is fatal: \(rec.all)")
    }

    /// RED-now. React Native's JS fatal handler reports `isCrash: true, source: "crash"`, then calls the
    /// bridge's `flushSpans` (public `flush()`). The report's flush is fatal; the app-style flush is not.
    func testFlushing_onReactNativeJsFatal_isFatal_andTheBridgeFlushAfterItIsNot() {
        let rum = CoralogixRum(options: Self.options(), sdkFramework: .reactNative(version: "1.0.0"))
        rum.crashDeliveryStore = CrashDeliveryStore.temporary()
        defer {
            rum.shutdown()
            CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        }
        let rec = subscribeAndSkipCurrentState()

        rum.reportError(message: "js boom", stackTrace: [], errorType: "TypeError", isCrash: true, source: "crash")
        CoralogixRum.drainBus()
        XCTAssertTrue(rec.all.contains(.flushing(fatal: true)), "the JS fatal's flush is fatal: \(rec.all)")

        rec.clear()
        rum.flush()
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.all, [.flushing(fatal: false)], "the bridge's flush() after it stays a routine flush")
    }

    /// RED-now. Flutter reports a crash through the obfuscated overload with `isCrash: true`: fatal Flushing.
    func testFlushing_onFlutterObfuscatedCrashReport_isFatal() {
        let rum = CoralogixRum(options: Self.options(), sdkFramework: .flutter(version: "1.0.0"))
        defer {
            rum.shutdown()
            CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        }
        let rec = subscribeAndSkipCurrentState()

        rum.reportError(message: "dart boom", obfuscatedStackTrace: ["0x00000000003da15f"], arch: "arm64",
                        buildId: "build", isCrash: true)
        CoralogixRum.drainBus()

        XCTAssertTrue(rec.all.contains(.flushing(fatal: true)), "the Dart crash report's flush is fatal: \(rec.all)")
    }

    /// GUARD. A hybrid error that is not a crash flushes nothing, so it sends no Flushing at all.
    func testNonCrashHybridError_sendsNoFlushing() {
        let rum = CoralogixRum(options: Self.options(), sdkFramework: .flutter(version: "1.0.0"))
        defer {
            rum.shutdown()
            CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        }
        let rec = subscribeAndSkipCurrentState()

        rum.reportError(message: "caught", stackTrace: [], errorType: "StateError", isCrash: false)
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.all.filter { if case .flushing = $0 { return true } else { return false } }, [],
                       "no flush, no Flushing: \(rec.all)")
    }

    /// RED-now (compile). A crash stored by an earlier launch and sent now flushes, but the process is not
    /// dying: not fatal.
    func testFlushing_onStoredCrashSentOnALaterLaunch_isNotFatal() throws {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let marker = HangMarker(detectedAt: Date(), pid: 1, session: nil, threads: nil, liveDelivered: false)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("rumbus-hang-\(UUID().uuidString).json")
        try JSONEncoder().encode(marker).write(to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let record = StoredCrashRecord.fixture(crashId: "stored-hang")
        let stored = StoredCrashRecord(crashId: record.crashId, kind: .anr, crashTime: record.crashTime,
                                       failedUploads: 0, session: record.session, counters: record.counters)
        let rec = subscribeAndSkipCurrentState()

        rum.sendStoredCrash(CrashDeliveryScheduler.Item(crashId: stored.crashId, copy: copy), as: stored) { _ in }
        CoralogixRum.drainBus()

        XCTAssertTrue(rec.all.contains(.flushing(fatal: false)), "the stored report's send is a RUM flush: \(rec.all)")
        XCTAssertFalse(rec.all.contains(.flushing(fatal: true)), "a report from an earlier launch is not fatal: \(rec.all)")
    }

    /// RED-now (compile). The batch timer's export is a RUM flush too: with an event queued and no flush() from
    /// the app, a non-fatal Flushing arrives on its own within a few batch intervals, and never a fatal one.
    func testFlushing_onTheBatchTimer_isNotFatal() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let flushed = expectation(description: "Flushing from the batch timer")
        flushed.assertForOverFulfill = false
        let rec = Recorder()
        subscriptions.append(CoralogixRum.subscribe { message in
            rec.record(message)
            if message == .flushing(fatal: false) { flushed.fulfill() }
        })

        rum.log(severity: .info, message: "queued-for-the-timer")

        wait(for: [flushed], timeout: TimeInterval(Global.BatchSpan.scheduleDelay.rawValue) * 4)
        XCTAssertFalse(rec.all.contains(.flushing(fatal: true)), "the timer's export is never fatal: \(rec.all)")
    }

    // MARK: - Session start time matches RUM's events

    /// RED-now. The player finds a replay by the session start time RUM's own events report, which RUM
    /// stamps in whole seconds. CurrentState must carry that same value, not the creation time's real
    /// milliseconds, or every replay of a session created mid-second is filed where the player never looks.
    func testCurrentState_sessionStartTime_equalsTheOneRumsExportedEventsReport() throws {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        try Self.makeTheSessionStartMidSecond(rum, sm)
        let sessionId = try XCTUnwrap(sm.sessionMetadata?.sessionId)

        let rec = subscribe()
        CoralogixRum.drainBus()
        guard case let .currentState(id, start, _, _, _, _, _, _, _, _)? = rec.all.first else {
            return XCTFail("first message must be CurrentState, got \(rec.all)")
        }
        XCTAssertEqual(id, sessionId, "Precondition: CurrentState is the live session")

        let exported = try exportedSessionStartTime(rum, sessionId: sessionId)
        XCTAssertEqual(start, exported, "CurrentState's sessionStartTime must equal RUM's exported session_creation_date")
    }

    /// RED-now. The same for SessionChanged after a rotation.
    func testSessionChanged_sessionStartTime_equalsTheOneRumsExportedEventsReport() throws {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        try Self.makeTheSessionStartMidSecond(rum, sm, rotateAtLeastOnce: true)
        CoralogixRum.drainBus()
        let sessionId = try XCTUnwrap(sm.sessionMetadata?.sessionId)
        guard case let .sessionChanged(id, start, _, _)? = rec.messages.last else {
            return XCTFail("expected SessionChanged last, got \(rec.messages)")
        }
        XCTAssertEqual(id, sessionId, "Precondition: the last SessionChanged is the live session")

        let exported = try exportedSessionStartTime(rum, sessionId: sessionId)
        XCTAssertEqual(start, exported, "SessionChanged's sessionStartTime must equal RUM's exported session_creation_date")
    }

    // MARK: - Delivery

    /// RED-now. One queue, publish order.
    func testMessagesArriveInPublishOrder() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()

        rum.setApplicationContext(application: "A", version: "1")
        rum.setApplicationContext(application: "B", version: "1")
        rum.setApplicationContext(application: "C", version: "1")
        rum.createNewSession()
        rum.flush()
        CoralogixRum.drainBus()

        let all = rec.all
        guard all.count == 5 else { return XCTFail("expected 5 messages, got \(all)") }
        XCTAssertEqual(Array(all[0..<3]), ["A", "B", "C"].map(Self.configUpdate(app:)))
        Self.assertSessionChanged(all[3], sm: sm, kept: true, idle: false)
        XCTAssertEqual(all[4], .flushing(fatal: false))
    }

    /// RED-now. A blocked handler does not block RUM's caller (fire-and-forget).
    func testBlockedHandler_doesNotBlockRumsCaller() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let callerWasBlocked = Flag()
        subscriptions.append(CoralogixRum.subscribe { message in
            guard message == Self.configUpdate(app: "Blocking") else { return }
            entered.signal()
            // Times out only if RUM's caller is stuck waiting for this handler.
            if release.wait(timeout: .now() + 5) == .timedOut { callerWasBlocked.set() }
        })

        rum.setApplicationContext(application: "Blocking", version: "1")
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "the handler must run on the bus queue")
        rum.setApplicationContext(application: "Next", version: "1")
        rum.createNewSession()
        rum.flush()
        release.signal()
        CoralogixRum.drainBus()

        XCTAssertFalse(callerWasBlocked.value, "RUM waited on a subscriber's handler")
    }

    /// RED-now. A handler that re-enters the bus and reads RUM's session does not deadlock.
    func testReentrantHandler_doesNotDeadlock() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let done = DispatchSemaphore(value: 0)
        let inner = Recorder()
        subscriptions.append(CoralogixRum.subscribe { message in
            guard message == Self.configUpdate(app: "Reenter") else { return }
            let sub = CoralogixRum.subscribe { inner.record($0) }
            CoralogixRum.publish(.recordingStarted(sessionId: sm.currentSessionId ?? ""))
            CoralogixRum.publish(.recordingStateChanged(sessionId: sm.currentSessionId ?? "", state: .start, reason: "api"))
            _ = sm.getSessionMetadata()
            _ = sm.isSessionSampledIn
            sub.cancel()
            done.signal()
        })

        rum.setApplicationContext(application: "Reenter", version: "1")
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success, "the re-entrant handler never finished")
        drainWithTimeout()
    }

    /// RED-now (compile). Lock order (session → bus): handlers reading the session lock while RUM rotates do not deadlock.
    func testHandlersReadingTheSessionWhileRumRotates_doNotDeadlock() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let seen = Recorder()
        subscriptions.append(CoralogixRum.subscribe { message in
            _ = sm.currentSessionId
            _ = sm.isSessionSampledIn
            seen.record(message)
        })

        let rotations = 50
        let finished = expectation(description: "rotations finished")
        DispatchQueue.global().async {
            for _ in 0..<rotations { rum.createNewSession() }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)
        drainWithTimeout()

        XCTAssertEqual(seen.messages.filter { if case .sessionChanged = $0 { return true }; return false }.count,
                       rotations, "every rotation delivered once")
    }

    /// RED-now. cancel() stops delivery of anything queued after it.
    func testCancel_stopsDeliveryOfLaterMessages() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = Recorder()
        let sub = CoralogixRum.subscribe { rec.record($0) }
        CoralogixRum.drainBus()
        XCTAssertEqual(rec.all.count, 1, "fixture: the subscription was live (CurrentState)")

        sub.cancel()
        rum.setApplicationContext(application: "After", version: "1")
        rum.createNewSession()
        rum.flush()
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.all.count, 1, "nothing after cancel(): \(rec.all)")
    }

    /// RED-now. Re-init after shutdown gives an existing subscriber CurrentState (not SessionChanged), carrying
    /// the new instance's session and config; a new subscriber gets the same.
    func testReinitAfterShutdown_existingSubscriberGetsCurrentStateWithTheNewConfig() {
        let rec = subscribe()
        let sm1 = Self.sessionManager()
        let rum1 = CoralogixRum(options: Self.options(), sessionManager: sm1)
        rum1.shutdown()
        let sm2 = Self.sessionManager()
        let rum2 = CoralogixRum(options: CoralogixExporterOptions(coralogixDomain: .EU1, environment: "test",
                                                                   application: "Reinit", version: "1.0",
                                                                   publicKey: "key-2", proxyUrl: "https://proxy.two"),
                                sessionManager: sm2)
        defer { rum2.shutdown() }
        CoralogixRum.drainBus()

        guard rec.messages.count == 3 else { return XCTFail("expected CurrentState, ShuttingDown, CurrentState: \(rec.messages)") }
        guard case .currentState? = rec.messages.first else { return XCTFail("\(rec.messages)") }
        XCTAssertEqual(rec.messages[1], .shuttingDown)
        guard case let .currentState(id, start, kept, idle, maskTag, key, domain, proxy, app, _) = rec.messages[2] else {
            return XCTFail("re-init sends CurrentState to an existing subscriber, got \(rec.messages[2])")
        }
        XCTAssertEqual(id, sm2.currentSessionId)
        Self.assertStartTime(start, of: sm2)
        XCTAssertTrue(kept)
        XCTAssertFalse(idle)
        XCTAssertEqual(maskTag, "cxMask")
        XCTAssertEqual(key, "key-2")
        XCTAssertEqual(domain, CoralogixDomain.EU1.rawValue)
        XCTAssertEqual(proxy, "https://proxy.two")
        XCTAssertEqual(app, "Reinit")

        let late = subscribe()
        CoralogixRum.drainBus()
        XCTAssertEqual(late.messages, [rec.messages[2]], "a new subscriber gets the same CurrentState")
    }

    /// GUARD (RED-now by compile only). Replay → RUM with no RUM handler is dropped.
    func testPublishWithNoRumHandler_isDroppedWithoutCrashing() {
        let messages: [ReplayToRum] = [
            .recordingStarted(sessionId: "s"),
            .recordingStateChanged(sessionId: "s", state: .stop, reason: "api"),
            .screenshotTaken(screenshotId: "shot", sessionId: "s", timestamp: 1),
            .replaySettings(settings: ["a": .string("x"), "b": .number(1), "c": .bool(true), "d": .null])
        ]
        messages.forEach(CoralogixRum.publish) // before init

        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let rec = subscribeAndSkipCurrentState()
        messages.forEach(CoralogixRum.publish) // after init, no handler installed
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages, [], "replay's messages are never echoed to subscribers")
    }

    // MARK: - Real rotation on the simulator

    /// RED-now (compile). A subscriber records a real session rotation driven through RUM's own
    /// SessionManager (the launch manager, the tap notification RUM observes).
    func testRealSessionRotation_fromATapAfterIdle_isRecordedBySubscriber() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        guard let sm = rum.sessionManager else { return XCTFail("RUM has a session manager") }
        let rec = subscribeAndSkipCurrentState()
        let oldId = sm.currentSessionId

        sm.lastActivity = Date().addingTimeInterval(-(16 * 60))
        NotificationCenter.default.post(name: .cxRumNotificationUserActions, object: nil)
        CoralogixRum.drainBus()

        let newId = sm.currentSessionId
        XCTAssertNotEqual(newId, oldId, "fixture: the tap after idle rotated the session")
        // The idle check never fired, so resume publishes only the new session (no idle: true first).
        XCTAssertEqual(rec.messages.count, 1, "\(rec.messages)")
        guard case let .sessionChanged(id, _, kept, idle)? = rec.messages.last else {
            return XCTFail("expected a SessionChanged, got \(rec.messages)")
        }
        XCTAssertEqual(id, newId)
        XCTAssertTrue(kept)
        XCTAssertFalse(idle)
    }

    /// GUARD. A message already queued for a subscription is not delivered once it is cancelled.
    func testCancel_dropsAMessageAlreadyQueued() {
        let rum = CoralogixRum(options: Self.options())
        defer { rum.shutdown() }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        subscriptions.append(CoralogixRum.subscribe { message in
            guard message == Self.configUpdate(app: "Hold") else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        })
        let second = Recorder()
        let secondSub = CoralogixRum.subscribe { second.record($0) }
        subscriptions.append(secondSub)
        CoralogixRum.drainBus()
        second.clear()

        rum.setApplicationContext(application: "Hold", version: "1")   // the first handler now holds the bus queue
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "fixture: the bus queue is held")
        rum.setApplicationContext(application: "Queued", version: "1") // queued behind it, for both subscriptions
        secondSub.cancel()
        release.signal()
        CoralogixRum.drainBus()

        XCTAssertEqual(second.all, [], "a cancelled subscription got a message queued before cancel()")
    }

    // MARK: - RUM's side of replay's messages

    /// RED-now. RUM never blocks the bus thread: its handler hands slow work (making and exporting the span a
    /// replay message asks for) off the bus queue, so RUM's own messages keep reaching subscribers meanwhile.
    func testSlowRumWorkOnAReplayMessage_doesNotHoldUpTheBus() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let stuck = DispatchGroup()
        stuck.enter()
        let entered = DispatchSemaphore(value: 0)
        let tracer = MockTracer()
        rum.tracerProvider = {
            if !Thread.isMainThread {
                entered.signal()
                _ = stuck.wait(timeout: .now() + 5) // bounded, so a failed run cannot hang the suite
            }
            return tracer
        }
        let arrived = expectation(description: "ConfigUpdate delivered while RUM's span work is stuck")
        subscriptions.append(CoralogixRum.subscribe { message in
            if message == Self.configUpdate(app: "WhileBusy") { arrived.fulfill() }
        })

        CoralogixRum.publish(.recordingStateChanged(sessionId: sm.currentSessionId ?? "", state: .start, reason: "api"))
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "fixture: RUM started its work on the message")
        rum.setApplicationContext(application: "WhileBusy", version: "1")
        let result = XCTWaiter().wait(for: [arrived], timeout: 1)
        stuck.leave()
        drainWithTimeout()

        XCTAssertEqual(result, .completed, "the bus queue waited on RUM's handling of a replay message")
    }

    /// RED-now. The old session's end-of-session cleanup runs after the rotation released the session lock, so
    /// a RecordingStarted for the NEW session handled in between was wiped. The new session keeps its flag.
    func testRecordingStartedForTheNewSession_survivesTheOldSessionsCleanup() {
        let sm = Self.sessionManager()
        let rum = CoralogixRum(options: Self.options(), sessionManager: sm)
        defer { rum.shutdown() }
        let cleanup = sm.sessionEndedCallback
        XCTAssertNotNil(cleanup, "fixture: RUM installs its end-of-session cleanup")
        // Stands for replay's RecordingStarted landing after the rotation, before the old session's cleanup.
        sm.sessionEndedCallback = {
            if let id = sm.currentSessionId { sm.markRecorded(id) }
            cleanup?()
        }

        rum.createNewSession()

        XCTAssertTrue(sm.hasRecording, "the new session's recording flag was wiped by the old session's cleanup")
        XCTAssertTrue(sm.doesSessionHasRecording())
    }

    // MARK: - Helpers

    /// Rotates until the live session was created at least 1 ms into a second, so a millisecond start time
    /// and a whole-second one cannot agree by chance (a creation exactly on the second is ~1 in 1000).
    private static func makeTheSessionStartMidSecond(_ rum: CoralogixRum, _ sm: SessionManager,
                                                     rotateAtLeastOnce: Bool = false) throws {
        func midSecond() -> Bool {
            guard let created = sm.sessionMetadata?.sessionCreationDate else { return false }
            let millisIntoTheSecond = (created - created.rounded(.down)) * 1000
            return millisIntoTheSecond >= 1 && millisIntoTheSecond < 999
        }
        if rotateAtLeastOnce { rum.createNewSession() }
        for _ in 0..<20 where !midSecond() { rum.createNewSession() }
        XCTAssertTrue(midSecond(), "Precondition: the live session started mid-second")
    }

    /// The `session_context.session_creation_date` RUM uploads on a log in session `sessionId`.
    private func exportedSessionStartTime(_ rum: CoralogixRum, sessionId: String,
                                          file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let uploader = CapturingSpanUploader()
        try XCTUnwrap(rum.coralogixExporter, file: file, line: line).spanUploader = uploader
        let marker = "start-time-\(UUID().uuidString)"
        rum.log(severity: .info, message: marker)
        let flushed = expectation(description: "flushed")
        rum.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 10)
        let event = try XCTUnwrap(uploader.cxRumPayloads().first {
            ($0[Keys.logContext.rawValue] as? [String: Any])?[Keys.message.rawValue] as? String == marker
        }, "the log must upload", file: file, line: line)
        let session = try XCTUnwrap(event[Keys.sessionContext.rawValue] as? [String: Any], file: file, line: line)
        XCTAssertEqual(session[Keys.sessionId.rawValue] as? String, sessionId, "Precondition: the event is in the live session",
                       file: file, line: line)
        return try XCTUnwrap(session[Keys.sessionCreationDate.rawValue] as? Int, "exported session_creation_date",
                             file: file, line: line)
    }

    private func subscribe() -> Recorder {
        let rec = Recorder()
        subscriptions.append(CoralogixRum.subscribe { rec.record($0) })
        return rec
    }

    /// Subscribes after init, checks the sticky CurrentState arrived, and clears it.
    private func subscribeAndSkipCurrentState(file: StaticString = #filePath, line: UInt = #line) -> Recorder {
        let rec = subscribe()
        CoralogixRum.drainBus()
        if case .currentState? = rec.all.first {} else {
            XCTFail("expected the sticky CurrentState first, got \(rec.all)", file: file, line: line)
        }
        rec.clear()
        return rec
    }

    private func drainWithTimeout(file: StaticString = #filePath, line: UInt = #line) {
        let drained = expectation(description: "bus drained")
        DispatchQueue.global().async {
            CoralogixRum.drainBus()
            drained.fulfill()
        }
        wait(for: [drained], timeout: 10) // a deadlocked bus queue never drains
    }

    /// The ConfigUpdate `options()` produces after `setApplicationContext(application: app, …)`.
    private static func configUpdate(app: String) -> RumToReplay {
        .configUpdate(publicKey: "test-key", domain: CoralogixDomain.US2.rawValue, proxyUrl: nil, applicationName: app)
    }

    private static func options(sampleRate: Int = 100, application: String = "TestApp",
                                alwaysTrackSessionsWithErrors: Bool = false,
                                onlyWithErrorConfig: SessionWithErrorConfig? = nil) -> CoralogixExporterOptions {
        CoralogixExporterOptions(coralogixDomain: .US2,
                                 userContext: nil,
                                 environment: "test",
                                 application: application,
                                 version: "1.0.0",
                                 publicKey: "test-key",
                                 ignoreUrls: [],
                                 ignoreErrors: [],
                                 labels: nil,
                                 sessionSampleRate: sampleRate,
                                 excludeFromSampling: [],
                                 alwaysTrackSessionsWithErrors: alwaysTrackSessionsWithErrors,
                                 onlyWithErrorConfig: onlyWithErrorConfig,
                                 instrumentations: nil,
                                 debug: false)
    }

    private static func sessionManager() -> SessionManager {
        SessionManager(snapshotStore: SessionSnapshotStore())
    }

    /// A RUM whose session manager hands its idle checks to the test; attaching the bus armed one.
    private static func rumWithIdleArms() -> (CoralogixRum, SessionManager, IdleArms) {
        let sm = sessionManager()
        let arms = IdleArms()
        sm.scheduleIdleCheck = { delay, check in arms.append(delay, check) }
        let rum = CoralogixRum(options: options(), sessionManager: sm)
        return (rum, sm, arms)
    }

    private static func expire(_ sm: SessionManager) {
        guard var metadata = sm.sessionMetadata else { return XCTFail("no session to expire") }
        metadata.sessionCreationDate = Date().addingTimeInterval(-3601).timeIntervalSince1970
        sm.sessionMetadata = metadata
    }

    private static func assertStartTime(_ start: Int, of sm: SessionManager,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let seconds = sm.sessionMetadata?.sessionCreationDate ?? 0
        XCTAssertGreaterThan(start, 1_600_000_000_000, "epoch milliseconds, not seconds", file: file, line: line)
        // Whole seconds, as RUM's own events stamp it (the player looks replays up by that value).
        XCTAssertEqual(start, Int(seconds) * 1000, file: file, line: line)
    }

    private static func assertSessionChanged(_ message: RumToReplay?, sm: SessionManager, kept: Bool, idle: Bool,
                                             file: StaticString = #filePath, line: UInt = #line) {
        guard case let .sessionChanged(id, start, k, i)? = message else {
            return XCTFail("expected SessionChanged, got \(String(describing: message))", file: file, line: line)
        }
        XCTAssertEqual(id, sm.currentSessionId, "the live session", file: file, line: line)
        assertStartTime(start, of: sm, file: file, line: line)
        XCTAssertEqual(k, kept, "kept", file: file, line: line)
        XCTAssertEqual(i, idle, "idle", file: file, line: line)
    }
}

/// Every message, and (`messages`) every one but Flushing, which the batch timer may send at any time.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RumToReplay] = []
    func record(_ message: RumToReplay) { lock.lock(); recorded.append(message); lock.unlock() }
    func clear() { lock.lock(); recorded = []; lock.unlock() }
    var all: [RumToReplay] { lock.lock(); defer { lock.unlock() }; return recorded }
    var messages: [RumToReplay] { all.filter { if case .flushing = $0 { return false } else { return true } } }
}

private final class IdleArms: @unchecked Sendable {
    private let lock = NSLock()
    private var arms: [(delay: TimeInterval, check: () -> Void)] = []
    func append(_ delay: TimeInterval, _ check: @escaping () -> Void) {
        lock.lock(); arms.append((delay, check)); lock.unlock()
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return arms.count }
    var last: (delay: TimeInterval, check: () -> Void)? { lock.lock(); defer { lock.unlock() }; return arms.last }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
