//
//  SecondInitIgnoredTests.swift
//
//  One SDK per process, as on Android 3.0.0 (`CoralogixRum.initialize` returns early and logs
//  "CoralogixRum is already initialized!"). A second `CoralogixRum(options:…)` while an instance is live —
//  no `shutdown()` between — is ignored: no second SDK is built and the live SDK keeps its options.
//
//  CONTRACT these tests pin:
//
//  1. The guard is the first statement of `init`: check and claim are one hold of `liveInstanceLock`; an
//     ignored init builds nothing (no session manager, exporter, tracer provider, swizzle, instrumentation,
//     bus handler, `mobileSDK` or `Log.isDebug` write) and logs the warning at warning level.
//  2. RUM keeps itself alive until `shutdown()`: an instance the app drops without shutting it down stays
//     live (bus, session, exporter), so a later init is still ignored. Shutdown lets it go.
//  3. The ignored instance is the app's handle to the live SDK: every call on it is forwarded to the live
//     instance (as Android's singleton handle works), `isInitialized` and `getSessionId` included, and its
//     `shutdown()` shuts the live SDK down.
//  4. A shut-down instance stays off: another instance's init does not turn it back on, and its calls
//     neither emit nor stop the new SDK.
//  5. Init and `shutdown()` are serialised like Android's synchronized initialize/shutdown (one recursive
//     lifecycle lock). Whoever takes it first runs first: a shutdown racing an init waits for it and the SDK
//     ends OFF; an init racing a shutdown runs after it and ends LIVE with its own options. Never the zombie:
//     a built instance whose `isInitialized` is false because a shutdown that started before it finished
//     after it. Shutdown does NOT hold the lock through its bounded (5 s) wait for pending sends: no
//     main-thread init freezes behind another thread's shutdown.
//

import XCTest
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif
@_spi(RumBus) @testable import Coralogix

final class SecondInitIgnoredTests: XCTestCase {

    private var rums: [CoralogixRum] = []
    private var subscriptions: [RumBusSubscription] = []
    private var savedLogger: CXLogger!
    private var savedDebug = false

    override func setUp() {
        super.setUp()
        savedLogger = Log.shared
        savedDebug = Log.isDebug
        CoralogixRum.isInitialized = false
        // An instance another test left running would still be live: one init + shutdown clears it.
        CoralogixRum(options: Self.options(application: "Reset")).shutdown()
        CoralogixRum.drainBus()
    }

    override func tearDown() {
        subscriptions.forEach { $0.cancel() }
        subscriptions = []
        rums.reversed().forEach { $0.shutdown() }
        rums = []
        CoralogixRum.isInitialized = false
        Log.shared = savedLogger
        Log.isDebug = savedDebug
        CoralogixExporter.testExportCallback = nil
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        super.tearDown()
    }

    // MARK: - The live SDK is unchanged

    /// RED-now: today the second init supersedes the first, so the live options are "Second".
    func testSecondInitWhileLive_liveOptionsStayTheFirst() throws {
        start(Self.options(application: "First", key: "key-1"))
        start(Self.options(application: "Second", key: "key-2"))
        let config = try XCTUnwrap(Self.liveConfig())
        XCTAssertEqual(config.application, "First")
        XCTAssertEqual(config.publicKey, "key-1")
    }

    /// RED-now: today the second instance becomes the live one and registers its own tracer provider.
    func testSecondInitWhileLive_firstInstanceStaysTheLiveOne() throws {
        let first = start(Self.options(application: "First"))
        let sessionId = try XCTUnwrap(first.getSessionId)
        let provider = try XCTUnwrap(first.tracerProviderSdk)

        start(Self.options(application: "Second"))

        XCTAssertTrue(CoralogixRum.liveInstance === first, "the first instance stays the live one")
        XCTAssertTrue(first.isInitialized)
        XCTAssertEqual(first.getSessionId, sessionId, "the live session is not rotated")
        XCTAssertTrue((OpenTelemetry.instance.tracerProvider as AnyObject) === provider,
                      "no second tracer provider is registered")
    }

    /// GUARD for the build half; RED-now for the handle half (today the ignored instance says it is not
    /// initialized and has no session).
    func testSecondInitWhileLive_buildsNoSecondSdk_andItsHandleReportsTheLiveOne() {
        let first = start(Self.options(application: "First"))
        XCTAssertTrue(first.isInstrumentationInstalled(.lifeCycle), "fixture: a live init installs instrumentations")

        let second = start(Self.options(application: "Second"))

        XCTAssertNil(second.coralogixExporter, "no second exporter")
        XCTAssertNil(second.tracerProviderSdk, "no second tracer provider")
        XCTAssertNil(second.sessionManager, "no second session")
        XCTAssertTrue(second.isInitialized, "the ignored instance answers for the live SDK")
        XCTAssertNotNil(first.getSessionId)
        XCTAssertEqual(second.getSessionId, first.getSessionId, "the ignored instance answers with the live session")
        for type in [CoralogixExporterOptions.InstrumentationType.lifeCycle, .userActions, .network,
                     .errors, .mobileVitals, .anr] {
            XCTAssertFalse(second.isInstrumentationInstalled(type), "no \(type) re-install")
        }
    }

    /// RED-now: today the second init overwrites `mobileSDK`, `Log.isDebug`, and (through the default
    /// `SessionManager.forLaunch()`) the crash context's session.
    func testSecondInitWhileLive_leavesProcessWideStateAlone() throws {
        let first = start(Self.options(application: "First", debug: false), framework: .swift)
        let liveSession = try XCTUnwrap(first.getSessionId)
        XCTAssertEqual(Self.crashContextSessionId(), liveSession, "fixture: the crash context names the live session")

        start(Self.options(application: "Second", debug: true), framework: .flutter(version: "9.9.9"))

        XCTAssertEqual(CoralogixRum.mobileSDK.sdkFramework, .swift, "the framework stays the live one's")
        XCTAssertFalse(Log.isDebug, "debug logging stays the live one's")
        XCTAssertEqual(Self.crashContextSessionId(), liveSession,
                       "crashes still file under the live session (the default session manager must not be built)")
    }

    // MARK: - The warning

    /// RED-now: nothing is logged today.
    func testSecondInitWhileLive_logsAlreadyInitializedWarning() {
        let logger = RecordingLogger()
        Log.shared = logger
        start(Self.options(application: "First", debug: true))
        XCTAssertFalse(logger.contains(Self.warning), "fixture: a first init does not warn")

        start(Self.options(application: "Second", debug: true))

        XCTAssertEqual(logger.entries.filter { $0.message == Self.warning }.map(\.level), [.warning],
                       "exactly one warning, at warning level")
    }

    // MARK: - The bus

    /// RED-now: today the second init gives an existing subscriber a SessionChanged for its session.
    func testSecondInitWhileLive_publishesNothingOnTheBus() {
        start(Self.options(application: "First"))
        let rec = subscribeAndSkipCurrentState()

        start(Self.options(application: "Second"))
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages, [])
    }

    // MARK: - The ignored instance forwards to the live SDK

    /// RED-now: today the ignored instance's calls do nothing and its shutdown leaves the live SDK running.
    func testIgnoredInstance_forwardsItsCallsToTheLiveSdk() throws {
        let first = start(Self.options(application: "First"))
        let rec = subscribeAndSkipCurrentState()
        let second = start(Self.options(application: "Second"))
        CoralogixRum.drainBus()
        rec.clear()

        XCTAssertEqual(second.networkRequestSampling(), first.networkRequestSampling(),
                       "sampling is answered for the live session")
        XCTAssertNotNil(second.networkRequestSampling().sessionId)

        second.set(labels: ["from": "second"])
        second.setUserContext(userContext: UserContext(userId: "second", userName: "s", userEmail: "s@s", userMetadata: [:]))
        XCTAssertEqual(second.labels?["from"] as? String, "second")
        XCTAssertEqual(second.userContext?.userId, "second")
        let config = try XCTUnwrap(Self.liveConfig())
        XCTAssertEqual(config.labels?["from"] as? String, "second", "the live SDK took the labels")
        XCTAssertEqual(config.userContext?.userId, "second", "the live SDK took the user context")

        second.setApplicationContext(application: "Renamed", version: "9")
        XCTAssertEqual(Self.liveConfig()?.application, "Renamed", "the live SDK took the application context")

        let before = try XCTUnwrap(first.getSessionId)
        second.createNewSession()
        let after = try XCTUnwrap(first.getSessionId)
        XCTAssertNotEqual(after, before, "the live session rotated")
        XCTAssertEqual(second.getSessionId, after)
        CoralogixRum.drainBus()
        XCTAssertTrue(rec.messages.contains(.configUpdate(publicKey: "test-key", domain: CoralogixDomain.US2.rawValue,
                                                          proxyUrl: nil, applicationName: "Renamed")),
                      "\(rec.messages)")
        XCTAssertTrue(rec.messages.contains { if case .sessionChanged(after, _, _, _) = $0 { return true }; return false },
                      "\(rec.messages)")

        second.shutdown()
        CoralogixRum.drainBus()

        XCTAssertFalse(first.isInitialized, "the handle's shutdown stops the live SDK")
        XCTAssertNil(Self.liveConfig())
        XCTAssertFalse(second.isInitialized)
        XCTAssertEqual(rec.messages.last, .shuttingDown, "\(rec.messages)")
    }

    /// RED-now: today the ignored instance's report is dropped.
    func testIgnoredInstanceReportError_reachesTheLiveSdk() {
        let first = start(makeSamplingOptions(sampleRate: 100, exclude: [])) // the fixture ReportErrorDataLabelsTests sends through
        let uploader = StubUploader()
        first.coralogixExporter?.spanUploader = uploader
        let second = start(Self.options(application: "Second"))

        second.reportError(exception: NSException(name: .genericException, reason: "from-second", userInfo: nil))
        first.reportError(exception: NSException(name: .genericException, reason: "from-live", userInfo: nil))
        second.flush()

        XCTAssertTrue(waitUntil { ["from-second", "from-live"].allSatisfy(uploader.errorMessages.contains) },
                      "both reports reach the live exporter: \(uploader.errorMessages)")
    }

    /// RED-now: today these calls on the ignored instance export nothing. Forwarded, they export through the
    /// live SDK, stamped with its session (never session-less).
    func testIgnoredInstanceMeasurementAndHybridCalls_exportThroughTheLiveSdk() throws {
        let exported = ExportedTexts()
        CoralogixExporter.testExportCallback = { spans in exported.add(spans.map { "\($0.name) \($0.attributes)" }) }
        // A hybrid framework, so the live instance accepts hybrid interactions.
        let first = start(makeSamplingOptions(sampleRate: 100, exclude: []), framework: .flutter(version: "1.0.0"))
        first.coralogixExporter?.spanUploader = StubUploader()
        let second = start(Self.options(application: "Second"))
        let liveSession = try XCTUnwrap(first.getSessionId)

        second.sendCustomMeasurement(name: "second-measure", value: 1)
        second.setUserInteraction([Keys.eventName.rawValue: "click", Keys.targetElement.rawValue: "second-button"])
        second.setNetworkRequestContext(dictionary: [Keys.url.rawValue: "https://second.example.com/x",
                                                     Keys.method.rawValue: "GET", Keys.statusCode.rawValue: 200])
        second.flush()

        let markers = ["second-measure", "second-button", "second.example.com"]
        XCTAssertTrue(waitUntil { markers.allSatisfy { m in exported.texts.contains { $0.contains(m) } } },
                      "the forwarded calls export: \(exported.texts)")
        for text in exported.texts where markers.contains(where: text.contains) {
            XCTAssertTrue(text.contains(liveSession), "a forwarded span carries the live session: \(text)")
        }
    }

    // MARK: - A shut-down instance stays off

    /// RED-now: today `isInitialized` is process-wide, so the shut-down instance says it is on again once
    /// another instance inits, and its calls emit through the new SDK's tracer provider.
    func testShutDownInstance_staysOffWhenAnotherInits() throws {
        let exported = ExportedTexts()
        CoralogixExporter.testExportCallback = { spans in exported.add(spans.map { "\($0.name) \($0.attributes)" }) }
        let old = start(makeSamplingOptions(sampleRate: 100, exclude: []))
        old.shutdown()
        let next = start(makeSamplingOptions(sampleRate: 100, exclude: []))
        next.coralogixExporter?.spanUploader = StubUploader()
        XCTAssertTrue(CoralogixRum.liveInstance === next, "fixture: the new instance is live")

        XCTAssertFalse(old.isInitialized, "a shut-down instance stays off")
        old.log(severity: .error, message: "from-old")
        old.sendCustomMeasurement(name: "old-measure", value: 1)
        next.log(severity: .error, message: "from-next")
        next.flush()
        old.shutdown()

        XCTAssertTrue(waitUntil { exported.texts.contains { $0.contains("from-next") } },
                      "the live instance exports: \(exported.texts)")
        XCTAssertEqual(exported.texts.filter { $0.contains("from-old") || $0.contains("old-measure") }, [],
                       "nothing from the shut-down instance")
        XCTAssertTrue(next.isInitialized, "a repeat shutdown of the old instance does not stop the new one")
        XCTAssertTrue(CoralogixRum.liveInstance === next)
    }

    // MARK: - Racing inits (N4)

    /// Exactly one racer builds an SDK; the rest build nothing and forward to it. 10 rounds, the winner shut
    /// down between them.
    func testRacingInits_exactlyOneIsLive_theRestForwardToIt() {
        let n = 8
        for round in 0..<10 {
            Log.isDebug = true // the racers warn before the winner's own `debug: true` may have landed
            let logger = RecordingLogger()
            Log.shared = logger
            let rec = BusRecorder()
            let subscription = CoralogixRum.subscribe { rec.record($0) }
            let racers = racingInits(n, round: round)
            CoralogixRum.drainBus()
            subscription.cancel()

            let live = racers.filter { $0.coralogixExporter != nil && $0.sessionManager != nil }
            guard live.count == 1, let winner = live.first else {
                XCTFail("round \(round): \(live.count) of \(n) racers are live")
                racers.forEach { $0.shutdown() }
                continue
            }
            for racer in racers where racer !== winner {
                XCTAssertTrue(racer.isInitialized, "round \(round): a loser's handle answers for the live SDK")
                XCTAssertEqual(racer.getSessionId, winner.getSessionId, "round \(round)")
                XCTAssertNil(racer.coralogixExporter, "round \(round)")
                XCTAssertNil(racer.sessionManager, "round \(round)")
            }
            XCTAssertTrue(CoralogixRum.liveInstance === winner, "round \(round)")
            XCTAssertEqual(Self.liveConfig()?.application, winner.options?.application, "round \(round)")
            XCTAssertTrue((OpenTelemetry.instance.tracerProvider as AnyObject) === winner.tracerProviderSdk, "round \(round)")
            XCTAssertEqual(logger.entries.filter { $0.message == Self.warning }.count, n - 1, "round \(round)")
            XCTAssertEqual(rec.messages.filter { if case .currentState = $0 { return true }; return false }.count, 1,
                           "round \(round): \(rec.messages)")
            XCTAssertEqual(rec.messages.filter { if case .sessionChanged = $0 { return true }; return false }.count, 0,
                           "round \(round): \(rec.messages)")
            winner.shutdown()
        }
    }

    /// RED-now (one live) + GUARD (no deadlock): an init on the main thread racing one on a background queue,
    /// with swizzling on — the background init hops network swizzling to main and waits up to 0.5 s for it.
    func testMainInitRacingABackgroundInit_finishesWithOneLive() {
        for round in 0..<5 {
            let gate = DispatchSemaphore(value: 0)
            let box = RumBox()
            let done = expectation(description: "background init \(round)")
            DispatchQueue.global(qos: .userInitiated).async {
                gate.wait()
                box.rum = CoralogixRum(options: Self.options(application: "Background-\(round)"))
                done.fulfill()
            }
            let started = Date()
            gate.signal()
            let onMain = CoralogixRum(options: Self.options(application: "Main-\(round)"))
            wait(for: [done], timeout: 10)
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "round \(round)")
            let both = [onMain] + (box.rum.map { [$0] } ?? [])
            rums.append(contentsOf: both)
            XCTAssertEqual(both.filter { $0.coralogixExporter != nil }.count, 1, "round \(round): one SDK is built")
            both.forEach { $0.shutdown() }
        }
    }

    /// GUARD (passes now): `shutdown()` on a background queue racing an init on main finishes. init and shutdown
    /// are serialized (human ruling); this pins that the race still finishes.
    func testBackgroundShutdownRacingAMainInit_finishes() {
        for round in 0..<5 {
            let old = start(Self.options(application: "Old-\(round)"))
            let gate = DispatchSemaphore(value: 0)
            let done = expectation(description: "background shutdown \(round)")
            DispatchQueue.global(qos: .userInitiated).async {
                gate.wait()
                old.shutdown()
                done.fulfill()
            }
            let started = Date()
            gate.signal()
            let next = start(Self.options(application: "Next-\(round)"))
            wait(for: [done], timeout: 10)
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "round \(round)")
            next.shutdown()
            CoralogixRum.isInitialized = false // whichever way the race went, the next round starts from nothing
        }
    }

    // MARK: - Shutdown, then init

    /// GUARD today (passes now) — pins that the change keeps re-init after shutdown working, including
    /// after an ignored init.
    func testShutdownThenInit_takesTheNewOptions_evenAfterAnIgnoredInit() throws {
        let first = start(Self.options(application: "First"))
        start(Self.options(application: "Ignored"))
        first.shutdown()
        XCTAssertNil(Self.liveConfig(), "fixture: shut down")

        let next = start(Self.options(application: "Next", key: "key-n"))

        XCTAssertTrue(next.isInitialized)
        XCTAssertTrue(CoralogixRum.liveInstance === next)
        XCTAssertNotNil(next.coralogixExporter)
        let config = try XCTUnwrap(Self.liveConfig())
        XCTAssertEqual(config.application, "Next")
        XCTAssertEqual(config.publicKey, "key-n")
    }

    /// RED-now: today the live instance is held weakly, so an instance the app drops without `shutdown()` is
    /// freed: the bus goes quiet with no ShuttingDown and the next init runs a full startup.
    func testDroppedInstance_staysLiveUntilShutdown() throws {
        weak var dropped: CoralogixRum?
        autoreleasepool {
            let rum = CoralogixRum(options: Self.options(application: "Dropped"))
            dropped = rum
        }
        XCTAssertNotNil(dropped, "RUM keeps itself alive when the app drops the object")
        XCTAssertTrue(dropped.map { CoralogixRum.liveInstance === $0 } ?? false, "and it stays the live one")
        XCTAssertEqual(Self.liveConfig()?.application, "Dropped")
        let rec = BusRecorder()
        subscriptions.append(CoralogixRum.subscribe { rec.record($0) })
        CoralogixRum.drainBus()
        guard case let .currentState(_, _, _, _, _, _, _, _, app, _)? = rec.messages.first else {
            return XCTFail("the bus still reports the dropped instance: \(rec.messages)")
        }
        XCTAssertEqual(app, "Dropped")

        let next = start(Self.options(application: "Next"))
        XCTAssertNil(next.coralogixExporter, "a later init is ignored while the dropped instance runs")
        XCTAssertEqual(Self.liveConfig()?.application, "Dropped")

        autoreleasepool { Self.shutDownLiveInstance() }
        CoralogixRum.drainBus()

        XCTAssertEqual(rec.messages.last, .shuttingDown, "\(rec.messages)")
        XCTAssertNil(dropped, "after shutdown RUM lets the instance go")
    }

    // MARK: - Helpers

    private static let warning = "CoralogixRum is already initialized!"

    @discardableResult
    private func start(_ options: CoralogixExporterOptions, framework: SdkFramework = .swift) -> CoralogixRum {
        let rum = CoralogixRum(options: options, sdkFramework: framework)
        rums.append(rum)
        return rum
    }

    private static func options(application: String, key: String = "test-key", swizzling: Bool = true,
                                debug: Bool = false) -> CoralogixExporterOptions {
        CoralogixExporterOptions(coralogixDomain: .US2, environment: "test", application: application,
                                 version: "1.0", publicKey: key, enableSwizzling: swizzling, debug: debug)
    }

    /// `n` inits released together from background queues; waits with an expectation so the main run loop turns.
    private func racingInits(_ n: Int, round: Int) -> [CoralogixRum] {
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var made: [CoralogixRum] = []
        let done = expectation(description: "racers \(round)")
        done.expectedFulfillmentCount = n
        for i in 0..<n {
            DispatchQueue.global(qos: .userInitiated).async {
                gate.wait()
                let rum = CoralogixRum(options: Self.options(application: "Racer-\(round)-\(i)", swizzling: false, debug: true),
                                       sessionManager: SessionManager(snapshotStore: SessionSnapshotStore()))
                lock.lock(); made.append(rum); lock.unlock()
                done.fulfill()
            }
        }
        for _ in 0..<n { gate.signal() }
        wait(for: [done], timeout: 30)
        lock.lock()
        defer { lock.unlock() }
        rums.append(contentsOf: made)
        return made
    }

    private static func crashContextSessionId() -> String? {
        (CRXCrashContext.sections[Keys.crashContextSession.rawValue] as? [String: Any])?[Keys.sessionId.rawValue] as? String
    }

    /// The options the live SDK runs with, nil while RUM is down. The public `getConfig()` leaves out the
    /// upload values this reads; replay gets them on the bus instead.
    static func liveConfig() -> CoralogixExporterOptions? {
        CoralogixRum.liveInstanceLock.lock()
        let live = CoralogixRum.isInitialized ? CoralogixRum.liveInstance : nil
        CoralogixRum.liveInstanceLock.unlock()
        return live?.options
    }

    private static func shutDownLiveInstance() {
        CoralogixRum.liveInstanceLock.lock()
        let live = CoralogixRum.liveInstance
        CoralogixRum.liveInstanceLock.unlock()
        live?.shutdown()
    }

    private func subscribeAndSkipCurrentState(file: StaticString = #filePath, line: UInt = #line) -> BusRecorder {
        let rec = BusRecorder()
        subscriptions.append(CoralogixRum.subscribe { rec.record($0) })
        CoralogixRum.drainBus()
        if case .currentState? = rec.messages.first {} else {
            XCTFail("expected the sticky CurrentState first, got \(rec.messages)", file: file, line: line)
        }
        rec.clear()
        return rec
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }
}

// MARK: - S1: init and shutdown serialised (contract item 5)

extension SecondInitIgnoredTests {

    /// RED-now, deterministic: the shutdown is held at a point it reaches with `liveInstance` already cleared and the
    /// process-wide flag still on (the registry teardown ending a test-registered global span). Today the init passes
    /// the check in that gap, runs its whole startup, then the shutdown switches it off: the zombie. After the change
    /// the init waits for the shutdown and ends LIVE with its own options.
    func testInitDuringShutdown_waitsForIt_andEndsLiveWithItsOptions() throws {
        for round in 0..<3 {
            let old = start(Self.options(application: "Old-\(round)", swizzling: false))
            let gate = SpanEndGate()
            CoralogixCustomGlobalSpanRegistry.shared.registerGlobalSpan(gate.span, ignoredInstruments: [])
            let shutdownDone = Flag()
            DispatchQueue.global(qos: .userInitiated).async { old.shutdown(); shutdownDone.set() }
            XCTAssertTrue(waitUntil { gate.entered.isSet }, "fixture round \(round): the shutdown reaches the registry teardown")

            let box = RumBox()
            let initDone = Flag()
            DispatchQueue.global(qos: .userInitiated).async {
                box.rum = CoralogixRum(options: Self.options(application: "New-\(round)", key: "key-\(round)", swizzling: false))
                initDone.set()
            }
            let initFinishedMidShutdown = waitUntil(timeout: 1) { initDone.isSet }
            gate.open()
            XCTAssertTrue(waitUntil(timeout: 10) { initDone.isSet && shutdownDone.isSet }, "round \(round): both finish")
            let new = try XCTUnwrap(box.rum)
            rums.append(new)

            XCTAssertFalse(initFinishedMidShutdown, "round \(round): the init must wait for the shutdown in progress")
            XCTAssertTrue(new.isInitialized,
                          "round \(round): zombie — non-inert (exporter: \(new.coralogixExporter != nil)) but switched off")
            XCTAssertTrue(CoralogixRum.liveInstance === new, "round \(round)")
            XCTAssertEqual(Self.liveConfig()?.application, "New-\(round)", "round \(round)")
            XCTAssertEqual(Self.liveConfig()?.publicKey, "key-\(round)", "round \(round)")
            new.shutdown()
            CoralogixRum.isInitialized = false // a failed round must not leave the next one live
        }
    }

    /// GUARD today (the free race rarely lands in the gap; the deterministic RED is the test above) — many rounds of
    /// an init and a shutdown of the live instance released together, each on its own queue. The end state is one of
    /// the two the order allows, never the zombie.
    func testShutdownRacingInit_endsInOneOfTheTwoDefinedStates() {
        var counts = (live: 0, off: 0)
        for round in 0..<30 {
            let old = start(Self.options(application: "Old-\(round)", swizzling: false))
            let gate = DispatchSemaphore(value: 0)
            let box = RumBox()
            let done = expectation(description: "race \(round)")
            done.expectedFulfillmentCount = 2
            DispatchQueue.global(qos: .userInitiated).async {
                gate.wait()
                box.rum = CoralogixRum(options: Self.options(application: "New-\(round)", swizzling: false))
                done.fulfill()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                gate.wait()
                old.shutdown()
                done.fulfill()
            }
            gate.signal(); gate.signal()
            wait(for: [done], timeout: 10)
            guard let new = box.rum else { XCTFail("round \(round): no instance"); continue }
            rums.append(new)

            // Shutdown first: the init runs after it and is live with its own options.
            let live = new.isInitialized && CoralogixRum.liveInstance === new
                && Self.liveConfig()?.application == "New-\(round)"
            // Init first: it is ignored (builds nothing), then the shutdown turns the SDK off.
            let off = !new.isInitialized && new.coralogixExporter == nil && new.sessionManager == nil
                && !CoralogixRum.isInitialized && CoralogixRum.liveInstance == nil && Self.liveConfig() == nil
            if live { counts.live += 1 } else if off { counts.off += 1 }
            XCTAssertTrue(live || off, "round \(round): undefined end state — new.isInitialized \(new.isInitialized), "
                          + "inert \(new.coralogixExporter == nil), global \(CoralogixRum.isInitialized), "
                          + "live is new \(CoralogixRum.liveInstance === new), config \(String(describing: Self.liveConfig()?.application))")
            new.shutdown()
            CoralogixRum.isInitialized = false
        }
        print("[second-init race] free race end states: live \(counts.live), off \(counts.off)")
    }

    /// GUARD (passes now). Through the public API a shutdown cannot overlap its own instance's init (the host has the
    /// reference only when init returns) and an already shut-down instance's shutdown is a no-op —
    /// the overlapping case is the one above. The closest reachable case: no instance live, a thread inits A, another
    /// shuts A down the moment `liveInstance` names it (mid-startup: after `attachBus`, before init returns). The SDK
    /// ends OFF and, after the change, the shutdown returns only once the init has (it waits for it).
    func testShutdownOfAnInFlightFirstInit_endsOff() {
        for round in 0..<20 {
            CoralogixRum.isInitialized = false
            let box = RumBox()
            let initDone = Flag()
            let initReturnedFirst = Flag()
            let done = expectation(description: "in-flight \(round)")
            done.expectedFulfillmentCount = 2
            DispatchQueue.global(qos: .userInitiated).async {
                box.rum = CoralogixRum(options: Self.options(application: "A-\(round)", swizzling: false))
                initDone.set()
                done.fulfill()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date().addingTimeInterval(10)
                var target: CoralogixRum?
                while target == nil && Date() < deadline {
                    CoralogixRum.liveInstanceLock.lock()
                    target = CoralogixRum.liveInstance
                    CoralogixRum.liveInstanceLock.unlock()
                }
                target?.shutdown()
                if initDone.isSet { initReturnedFirst.set() }
                done.fulfill()
            }
            wait(for: [done], timeout: 15)
            guard let a = box.rum else { XCTFail("round \(round): no instance"); continue }
            rums.append(a)
            XCTAssertFalse(a.isInitialized, "round \(round)")
            XCTAssertFalse(CoralogixRum.isInitialized, "round \(round)")
            XCTAssertNil(CoralogixRum.liveInstance, "round \(round)")
            XCTAssertNil(Self.liveConfig(), "round \(round)")
            XCTAssertTrue(initReturnedFirst.isSet, "round \(round): the shutdown returned before the init it raced")
        }
    }

    /// GUARD (no deadlock): with swizzling on (an off-main init hops network swizzling to main and waits up to 0.5 s),
    /// a main-thread init racing a background shutdown, then a background init racing a main-thread shutdown. Each
    /// round finishes within 10 s; the main thread is never blocked by the test (expectations only). Stalls allowed.
    func testMainAndBackgroundInitShutdownRaces_neverDeadlock() {
        var worst: TimeInterval = 0
        for round in 0..<4 {
            // Main init, background shutdown.
            var old = start(Self.options(application: "OldA-\(round)"))
            var gate = DispatchSemaphore(value: 0)
            var done = expectation(description: "background shutdown \(round)")
            DispatchQueue.global(qos: .userInitiated).async { [old, gate, done] in gate.wait(); old.shutdown(); done.fulfill() }
            var started = Date()
            gate.signal()
            start(Self.options(application: "MainInit-\(round)"))
            wait(for: [done], timeout: 10)
            var elapsed = Date().timeIntervalSince(started)
            worst = max(worst, elapsed)
            XCTAssertLessThan(elapsed, 10, "round \(round): main init / background shutdown")
            rums.reversed().forEach { $0.shutdown() }
            CoralogixRum.isInitialized = false

            // Background init, main shutdown.
            old = start(Self.options(application: "OldB-\(round)"))
            gate = DispatchSemaphore(value: 0)
            done = expectation(description: "background init \(round)")
            let box = RumBox()
            DispatchQueue.global(qos: .userInitiated).async { [gate, done] in
                gate.wait()
                box.rum = CoralogixRum(options: Self.options(application: "BackgroundInit-\(round)"))
                done.fulfill()
            }
            started = Date()
            gate.signal()
            old.shutdown()
            wait(for: [done], timeout: 10)
            elapsed = Date().timeIntervalSince(started)
            worst = max(worst, elapsed)
            XCTAssertLessThan(elapsed, 10, "round \(round): background init / main shutdown")
            if let rum = box.rum { rums.append(rum) }
            rums.reversed().forEach { $0.shutdown() }
            CoralogixRum.isInitialized = false
        }
        print("[second-init race] worst init/shutdown race wait: \(String(format: "%.3f", worst)) s")
    }
}

extension SecondInitIgnoredTests {

    /// RED-now: today the shutdown holds the lifecycle lock through its up-to-5 s wait for pending sends, so
    /// an init on the main thread freezes behind a shutdown running on another thread. The shutdown is held
    /// inside that wait (a span processor whose own shutdown blocks).
    func testShutdownWaitingOnPendingSends_doesNotHoldBackAnInitOnMain() throws {
        let old = start(Self.options(application: "Old", swizzling: false))
        let stall = ShutdownStall()
        try XCTUnwrap(old.tracerProviderSdk).addSpanProcessor(stall)
        let shutdownDone = Flag()
        DispatchQueue.global(qos: .userInitiated).async { old.shutdown(); shutdownDone.set() }
        XCTAssertTrue(waitUntil { stall.entered.isSet }, "fixture: the shutdown is waiting on pending sends")
        XCTAssertTrue(Thread.isMainThread, "fixture: the init below runs on main")

        let started = Date()
        let new = start(Self.options(application: "New", key: "key-new", swizzling: false))
        let initTook = Date().timeIntervalSince(started)
        stall.open()
        XCTAssertTrue(waitUntil(timeout: 10) { shutdownDone.isSet }, "the shutdown finishes")

        XCTAssertLessThan(initTook, 1, "the init on main waited \(initTook) s for another thread's shutdown")
        XCTAssertTrue(new.isInitialized, "the shutdown finishing after the init must not switch the new SDK off")
        XCTAssertTrue(CoralogixRum.liveInstance === new)
        XCTAssertEqual(Self.liveConfig()?.application, "New")
        XCTAssertEqual(Self.liveConfig()?.publicKey, "key-new")
    }

    /// A shutdown still waiting on pending sends when the next SDK has started must not wipe the view
    /// number the next SDK saved, even while a reader still holds the old view queue.
    func testLateShutdown_keepsTheNextSdksSavedViewNumber() throws {
        let keychain = LockedKeychain() // the simulator test host has no real keychain; both SDKs share this one
        let old = start(Self.options(application: "Old", swizzling: false))
        Self.useViewManager(ViewManager(keyChain: keychain), in: old)
        let stall = ShutdownStall()
        try XCTUnwrap(old.tracerProviderSdk).addSpanProcessor(stall)

        // A reader (an export thread reading view context, say) still on the old view queue.
        let readerHeld = Flag(), releaseReader = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { old.viewManager.syncSafe { readerHeld.set(); releaseReader.wait() } }
        XCTAssertTrue(waitUntil { readerHeld.isSet }, "fixture: a reader holds the old view queue")

        let shutdownDone = Flag()
        DispatchQueue.global(qos: .userInitiated).async { old.shutdown(); shutdownDone.set() }
        XCTAssertTrue(waitUntil { !old.isInitialized }, "fixture: the old shutdown has started")

        let box = RumBox(), newDone = Flag()
        DispatchQueue.global(qos: .userInitiated).async {
            let new = CoralogixRum(options: Self.options(application: "New", swizzling: false))
            Self.useViewManager(ViewManager(keyChain: keychain), in: new)
            new.viewManager.set(cxView: CXView(state: .notifyOnAppear, name: "Home"))
            new.viewManager.set(cxView: CXView(state: .notifyOnAppear, name: "Cart"))
            _ = new.viewManager.getViewNumber()
            box.rum = new
            newDone.set()
        }
        _ = waitUntil(timeout: 1) { newDone.isSet } // without the fix the new SDK is up before the reader lets go
        releaseReader.signal()
        stall.open()
        XCTAssertTrue(waitUntil(timeout: 10) { shutdownDone.isSet && newDone.isSet }, "both finish")
        if let new = box.rum { rums.append(new) }
        _ = old.viewManager.getViewNumber() // lets anything the old SDK queued run

        XCTAssertEqual(box.rum?.viewManager.getViewNumber(), 1, "fixture: the new SDK is on its second view")
        let saved = keychain.readStringFromKeychain(service: Keys.service.rawValue, key: Keys.storedViewNumber.rawValue)
        XCTAssertEqual(saved, "1", "the old SDK's late shutdown wiped the new SDK's saved view number")
    }

    private static func useViewManager(_ viewManager: ViewManager, in rum: CoralogixRum) {
        rum.viewManager = viewManager
        rum.coralogixExporter?.update(view: viewManager)
    }
}

/// A span processor whose shutdown blocks (bounded) until `open()`: the batch processor still sending.
private final class ShutdownStall: SpanProcessor, @unchecked Sendable {
    let entered = Flag()
    private let released = DispatchSemaphore(value: 0)

    func open() { released.signal() }

    var isStartRequired: Bool { false }
    var isEndRequired: Bool { false }
    func onStart(parentContext: SpanContext?, span: any ReadableSpan) {}
    func onEnd(span: any ReadableSpan) {}
    func shutdown(explicitTimeout: TimeInterval?) {
        entered.set()
        _ = released.wait(timeout: .now() + 10) // bounded, so a failed run cannot hang the suite
    }
    func forceFlush(timeout: TimeInterval?) {}
}

/// A global span whose end blocks the thread ending it (the registry teardown in `shutdown()`) until `open()`.
private final class SpanEndGate: SpanProcessor, @unchecked Sendable {
    let entered = Flag()
    private let released = DispatchSemaphore(value: 0)
    private(set) var span: (any Span)!
    private let provider = TracerProviderSdk()

    init() {
        provider.addSpanProcessor(self)
        span = provider.get(instrumentationName: "second-init-gate").spanBuilder(spanName: "second-init-gate").startSpan()
    }

    func open() { released.signal() }

    var isStartRequired: Bool { false }
    var isEndRequired: Bool { true }
    func onStart(parentContext: SpanContext?, span: any ReadableSpan) {}
    func onEnd(span: any ReadableSpan) {
        guard span.name == "second-init-gate" else { return }
        entered.set()
        _ = released.wait(timeout: .now() + 10) // bounded, so a failed round cannot hang the suite
    }
    func shutdown(explicitTimeout: TimeInterval?) {}
    func forceFlush(timeout: TimeInterval?) {}
}

/// A keychain in memory, safe from any thread.
private final class LockedKeychain: KeyChainProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    func readStringFromKeychain(service: String, key: String) -> String? {
        lock.lock(); defer { lock.unlock() }; return storage[key]
    }
    func writeStringToKeychain(service: String, key: String, value: String) {
        lock.lock(); defer { lock.unlock() }; storage[key] = value
    }
    func deleteFromKeychain(service: String, key: String) {
        lock.lock(); defer { lock.unlock() }; storage[key] = nil
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class RumBox: @unchecked Sendable {
    var rum: CoralogixRum?
}

private final class ExportedTexts: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    func add(_ texts: [String]) { lock.lock(); recorded.append(contentsOf: texts); lock.unlock() }
    var texts: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
}

private final class BusRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RumToReplay] = []
    func record(_ message: RumToReplay) { lock.lock(); recorded.append(message); lock.unlock() }
    func clear() { lock.lock(); recorded = []; lock.unlock() }
    var messages: [RumToReplay] { lock.lock(); defer { lock.unlock() }; return recorded }
}

private final class RecordingLogger: CXLogger, @unchecked Sendable {
    struct Entry { let level: LogLevel; let message: String }
    private let lock = NSLock()
    private var recorded: [Entry] = []
    var entries: [Entry] { lock.lock(); defer { lock.unlock() }; return recorded }
    func contains(_ message: String) -> Bool { entries.contains { $0.message == message } }
    func log(level: LogLevel, message: @autoclosure () -> String, metadata: [String: Any]?,
             file: String, function: String, line: Int) {
        let text = message()
        lock.lock(); recorded.append(Entry(level: level, message: text)); lock.unlock()
    }
}

private final class StubUploader: SpanUploading, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [[String: Any]] = []
    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        lock.lock(); events.append(contentsOf: spans); lock.unlock()
        return .delivered
    }
    var errorMessages: [String] {
        lock.lock(); defer { lock.unlock() }
        return events.compactMap {
            let cx = ($0[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any]
            return (cx?[Keys.errorContext.rawValue] as? [String: Any])?[Keys.errorMessage.rawValue] as? String
        }
    }
}
