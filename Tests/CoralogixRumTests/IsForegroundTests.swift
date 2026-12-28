//
//  IsForegroundTests.swift
//  CoralogixRumTests
//

import XCTest
import CoralogixInternal
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif
@testable import Coralogix

// MARK: - AppStateManager

final class AppStateManagerTests: XCTestCase {

    func test_transitions_reportEachState_andNotifyOncePerChange() {
        let sut = AppStateManager(readInitialState: { true })
        var changes = 0
        sut.onChange = { changes += 1 }

        sut.enterBackground()
        XCTAssertEqual(sut.isForeground, false)
        sut.enterBackground()
        sut.enterForeground()

        XCTAssertEqual(sut.isForeground, true)
        XCTAssertEqual(changes, 2, "a repeated state is not a change")
    }

    func test_initialState_onScreen_isForeground() {
        XCTAssertEqual(AppStateManager.isForegroundState(.active, opening: .notOpening), true)
        XCTAssertEqual(AppStateManager.isForegroundState(.inactive, opening: .notOpening), true,
                       "inactive is on screen: launching, or under Control Center")
    }

    /// An app with scenes reads `.background` while its launch is opening, even when the user is
    /// opening it: the SDK is usually initialized right there.
    func test_initialState_backgroundWhileAUserLaunchIsOpening_isForeground() {
        XCTAssertEqual(AppStateManager.isForegroundState(.background, opening: .user), true)
    }

    func test_initialState_backgroundOfASystemStartOrAnOpenedApp_isBackground() {
        XCTAssertEqual(AppStateManager.isForegroundState(.background, opening: .system), false)
        XCTAssertEqual(AppStateManager.isForegroundState(.background, opening: .notOpening), false)
    }

    /// A launch whose task role cannot be read (tvOS) or is not one the SDK knows: guessing either
    /// way would label every event of a background launch, so the flag stays out.
    func test_initialState_backgroundOfAnUndeterminedLaunch_isUnknown() {
        XCTAssertNil(AppStateManager.isForegroundState(.background, opening: .undetermined))
    }

    /// From React Native the SDK is initialized off the main thread, after the app became active.
    func test_madeOffTheMainThread_takesTheLastKnownStateAtOnce() throws {
        let sut = try makeOffTheMainThread(readInitialState: { false }, lastKnownState: { true })
        XCTAssertEqual(sut.isForeground, true, "the init event must not wait for the main thread")
    }

    func test_madeOffTheMainThread_withNothingKnown_waitsForTheMainThreadRead() throws {
        let sut = try makeOffTheMainThread(readInitialState: { true }, lastKnownState: { nil })
        XCTAssertNil(sut.isForeground, "applicationState can only be read on the main thread")

        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(sut.isForeground, true, "the read scheduled on the main thread fills the state")
    }

    func test_madeOffTheMainThread_aTransitionBeforeTheInitialRead_wins() throws {
        let sut = try makeOffTheMainThread(readInitialState: { true }, lastKnownState: { nil })
        sut.enterBackground()

        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(sut.isForeground, false, "the initial read only fills an unknown state")
    }

    func test_sceneStates_areBackground_onlyWhenNoSceneIsOnScreenOrConnecting() {
        XCTAssertTrue(AppStateManager.isInBackground(sceneStates: [.background]))
        XCTAssertTrue(AppStateManager.isInBackground(sceneStates: [.background, .background]))
        for onScreen in [UIScene.ActivationState.foregroundActive, .foregroundInactive, .unattached] {
            XCTAssertFalse(AppStateManager.isInBackground(sceneStates: [.background, onScreen]),
                           "one window of several left, another is \(onScreen.rawValue)")
        }
    }

    /// A semaphore, not an expectation: waiting on an expectation runs the main run loop, which
    /// would let the scheduled initial read run before the test looks.
    private func makeOffTheMainThread(readInitialState: @escaping () -> Bool?,
                                      lastKnownState: @escaping () -> Bool?) throws -> AppStateManager {
        var made: AppStateManager?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            made = AppStateManager(readInitialState: readInitialState, lastKnownState: lastKnownState)
            done.signal()
        }
        done.wait()
        return try XCTUnwrap(made)
    }
}

// MARK: - Payload

final class IsForegroundPayloadTests: XCTestCase {

    func test_stampedState_isSentAtTheCxRumTopLevel() throws {
        XCTAssertEqual(try payload(stamped: true)[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertEqual(try payload(stamped: false)[Keys.isForeground.rawValue] as? Bool, false)
    }

    func test_unknownState_isLeftOut_notSentAsForeground() throws {
        let cxRum = try payload(stamped: nil)
        XCTAssertFalse(cxRum.keys.contains(Keys.isForeground.rawValue),
                       "a missing flag means unknown; defaulting it would claim a state nobody saw")
    }

    func test_sessionRecord_keepsTheState_andAnOlderRecordDecodesAsUnknown() throws {
        var record = SessionSnapshotRecord.empty(sessionId: "s1")
        record.isForeground = false
        let decoded = try XCTUnwrap(record.json.flatMap(SessionSnapshotRecord.init(json:)))
        XCTAssertEqual(decoded.isForeground, false)

        let olderVersion = #"{"sessionId":"s1","errorCount":0,"viewCount":0,"actionCount":0,"hasRecording":false}"#
        let legacy = try XCTUnwrap(SessionSnapshotRecord(json: olderVersion))
        XCTAssertNil(legacy.isForeground)
        XCTAssertEqual(legacy.sessionId, "s1", "control: the older record still decodes")
    }

    private func payload(stamped isForeground: Bool?) throws -> [String: Any] {
        var attributes: [String: Any] = [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue(CoralogixEventType.log.rawValue),
            Keys.source.rawValue: AttributeValue("code"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)
        ]
        // As production stamps it: a bool attribute, read back through its String description.
        if let isForeground { attributes[Keys.spanIsForeground.rawValue] = AttributeValue.bool(isForeground) }
        let otel = MockSpanData(attributes: attributes, startTime: Date(), endTime: Date(),
                                spanId: "20", traceId: "30", name: "testSpan", kind: 1)
        let options = CoralogixExporterOptions(coralogixDomain: .US2, userContext: nil, environment: "PROD",
                                               application: "TestApp-iOS", version: "1.0",
                                               publicKey: "token", debug: true)
        let viewManager = ViewManager(keyChain: MockKeyChain())
        let builder = CxRumBuilder(otel: otel,
                                   versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                                   sessionManager: MockSessionManager(),
                                   viewManager: viewManager,
                                   networkManager: NetworkManager(),
                                   options: options)
        let cxRum = try XCTUnwrap(builder.build())
        var payloadBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: viewManager)
        return payloadBuilder.build()
    }
}

// MARK: - The app's own scene delegate

/// Records what each handler of the app saw when it ran.
private class RecordingSceneDelegate: NSObject {
    var onHandler: ((String) -> Void)?

    @objc func sceneWillEnterForeground(_ scene: AnyObject?) { onHandler?("return") }
    @objc func sceneDidEnterBackground(_ scene: AnyObject?) { onHandler?("leave") }
}

private final class InheritingSceneDelegate: RecordingSceneDelegate {}

private final class SceneDelegateWithoutHandlers: NSObject {}

final class SceneDelegateHookTests: XCTestCase {
    private var originals: [(method: Method, implementation: IMP)] = []
    private var observers: [NSObjectProtocol] = []
    private var calls: [String] = []
    private let returning = #selector(UISceneDelegate.sceneWillEnterForeground(_:))
    private let leaving = #selector(UISceneDelegate.sceneDidEnterBackground(_:))

    override func setUpWithError() throws {
        for selector in [returning, leaving] {
            let method = try XCTUnwrap(class_getInstanceMethod(RecordingSceneDelegate.self, selector))
            originals.append((method, method_getImplementation(method)))
        }
        for (name, call) in [(Notification.Name.cxSceneWillEnterForeground, "announce return"),
                             (Notification.Name.cxSceneDidEnterBackground, "announce leave")] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.calls.append(call)
            })
        }
    }

    override func tearDown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        originals.forEach { method_setImplementation($0.method, $0.implementation) }
        SceneDelegateHook.forgetHookedMethodsForTesting()
    }

    func test_eachChange_isAnnouncedOnce_beforeTheAppsHandler() {
        let delegate = makeDelegate(RecordingSceneDelegate())
        SceneDelegateHook.install(on: delegate)
        SceneDelegateHook.install(on: delegate)

        send(returning, to: delegate)
        send(leaving, to: delegate)

        XCTAssertEqual(calls, ["announce return", "return", "announce leave", "leave"])
    }

    func test_handlersInheritedFromASuperclass_areHookedOnce() {
        let base = makeDelegate(RecordingSceneDelegate())
        let inheriting = makeDelegate(InheritingSceneDelegate())
        SceneDelegateHook.install(on: inheriting)
        SceneDelegateHook.install(on: base)

        send(returning, to: inheriting)
        send(returning, to: base)

        XCTAssertEqual(calls, ["announce return", "return", "announce return", "return"])
    }

    /// An Objective-C app may call its own handler without a scene.
    func test_aHandlerCalledWithoutAScene_stillRuns() {
        let delegate = makeDelegate(RecordingSceneDelegate())
        SceneDelegateHook.install(on: delegate)

        delegate.perform(returning, with: nil)

        XCTAssertEqual(calls, ["announce return", "return"])
    }

    func test_aDelegateWithoutHandlers_getsNone() {
        let delegate = SceneDelegateWithoutHandlers()

        SceneDelegateHook.install(on: delegate)

        XCTAssertFalse(delegate.responds(to: returning), "UIKit must not start calling a handler the app does not have")
        XCTAssertFalse(delegate.responds(to: leaving))
    }

    private func makeDelegate<Delegate: RecordingSceneDelegate>(_ delegate: Delegate) -> Delegate {
        delegate.onHandler = { [weak self] in self?.calls.append($0) }
        return delegate
    }

    /// Through the runtime, as UIKit calls it.
    private func send(_ selector: Selector, to delegate: NSObject) {
        delegate.perform(selector, with: NSObject())
    }
}

// MARK: - End to end

final class IsForegroundEventTests: XCTestCase {
    private var rum: CoralogixRum?
    private let uploader = CapturingSpanUploader()

    override func tearDownWithError() throws {
        rum?.shutdown()
        rum = nil
        CoralogixRum.isInitialized = false
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func test_backgroundEvent_andEventsWhileInBackground_areNotForeground_untilTheAppReturns() throws {
        let rum = try start()
        rum.log(severity: .info, message: "before-background")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        rum.log(severity: .info, message: "while-in-background")
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        rum.log(severity: .info, message: "after-return")

        let background = try XCTUnwrap(waitForEvent { Self.lifeCycleType(of: $0) == Keys.appDidEnterBackgroundNotification.rawValue })
        XCTAssertEqual(background[Keys.isForeground.rawValue] as? Bool, false,
                       "the event sent when the app goes to the background is not foreground")
        XCTAssertEqual(try log("before-background")[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertEqual(try log("while-in-background")[Keys.isForeground.rawValue] as? Bool, false)
        XCTAssertEqual(try log("after-return")[Keys.isForeground.rawValue] as? Bool, true)
    }

    /// The app's own handlers run between the scene change and the application notification.
    func test_eventsInTheAppsOwnHandlers_carryTheStateTheAppIsMovingTo() throws {
        let changes: [(leave: Notification.Name, enter: Notification.Name)] = [
            (.cxSceneDidEnterBackground, .cxSceneWillEnterForeground),
            (UIScene.didEnterBackgroundNotification, UIScene.willEnterForegroundNotification)
        ]
        let rum = try start()
        for (index, change) in changes.enumerated() {
            NotificationCenter.default.post(name: change.leave, object: nil)
            rum.log(severity: .info, message: "leaving-\(index)")
            NotificationCenter.default.post(name: change.enter, object: nil)
            rum.log(severity: .info, message: "returning-\(index)")
        }

        for index in changes.indices {
            XCTAssertEqual(try log("leaving-\(index)")[Keys.isForeground.rawValue] as? Bool, false, "\(changes[index].leave)")
            XCTAssertEqual(try log("returning-\(index)")[Keys.isForeground.rawValue] as? Bool, true, "\(changes[index].enter)")
        }
    }

    func test_afterShutdown_sceneChangesNoLongerReachTheSdk() throws {
        let rum = try start()
        let state = try XCTUnwrap(rum.coralogixExporter).getAppStateManager()
        rum.shutdown()

        for name in [Notification.Name.cxSceneDidEnterBackground, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.post(name: name, object: nil)
        }

        XCTAssertEqual(state.isForeground, true)
    }

    /// The background notification flushes the batch, so this log is exported after the state turned
    /// to background: it must still report the state it was made in.
    func test_eventMadeInForeground_exportedAfterTheAppWentToBackground_staysForeground() throws {
        let rum = try start()
        rum.log(severity: .info, message: "made-in-foreground")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertEqual(try log("made-in-foreground")[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertEqual(rum.coralogixExporter?.getAppStateManager().isForeground, false,
                       "control: the app was in the background when the log was exported")
    }

    /// React Native and Flutter report through the same entry points, which stamp the state when the
    /// bridge call arrives.
    func test_reactNativeEvents_carryTheStateTheyArriveIn() throws {
        try assertHybridEventsCarryTheStateTheyArriveIn(.reactNative(version: "1.0.0"))
    }

    func test_flutterEvents_carryTheStateTheyArriveIn() throws {
        try assertHybridEventsCarryTheStateTheyArriveIn(.flutter(version: "1.0.0"))
    }

    /// A wrapper reports a request when it completes, so it echoes the state native gave it at the
    /// start; the state at completion never stands in for it.
    func test_hybridRequest_takesTheStateItStartedIn_notTheOneItCompletedIn() throws {
        let rum = try start(sdkFramework: .flutter(version: "1.0.0"))
        let state = try XCTUnwrap(rum.coralogixExporter).getAppStateManager()

        let startedInForeground = rum.networkRequestSampling().isForeground
        state.enterBackground()
        reportRequest("ended-in-background", startedInForeground: startedInForeground, to: rum)
        let startedInBackground = rum.networkRequestSampling().isForeground
        state.enterForeground()
        reportRequest("ended-in-foreground", startedInForeground: startedInBackground, to: rum)
        reportRequest("no-echo", startedInForeground: nil, to: rum)

        XCTAssertEqual(try request("ended-in-background")[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertEqual(try request("ended-in-foreground")[Keys.isForeground.rawValue] as? Bool, false)
        XCTAssertFalse(try request("no-echo").keys.contains(Keys.isForeground.rawValue),
                       "without the state at the start the flag is unknown, whatever the state at completion")
    }

    /// A native request is stamped when it starts, with the view and the user.
    func test_networkSpan_takesTheStateAtRequestStart() throws {
        let rum = try start()
        rum.coralogixExporter?.getAppStateManager().enterBackground()
        let builder = rum.tracerProvider().spanBuilder(spanName: "network")
        let url = try XCTUnwrap(URL(string: "https://example.com/start"))
        CoralogixRum.spanCustomizationStatic(request: URLRequest(url: url), spanBuilder: builder)
        rum.coralogixExporter?.getAppStateManager().enterForeground()
        let span = builder.startSpan()
        defer { span.end() }

        let attributes = try XCTUnwrap((span as? any ReadableSpan)?.toSpanData().attributes)
        XCTAssertNotNil(attributes[Keys.sessionId.rawValue], "precondition: the request was customized with a live session")
        XCTAssertEqual(attributes[Keys.spanIsForeground.rawValue]?.description, "false",
                       "the state when the request started, not when its span was opened later")
    }

    /// A first read that came out wrong (the SDK initialized again while the app was coming back)
    /// is corrected as soon as the app is on screen, and the become-active event already says so.
    func test_becomingActive_correctsAWrongState_beforeItsLifeCycleEvent() throws {
        let rum = try start()
        rum.coralogixExporter?.getAppStateManager().enterBackground()

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        let isBecomeActive = { (cxRum: [String: Any]) in
            Self.lifeCycleType(of: cxRum) == Keys.appDidBecomeActiveNotification.rawValue
        }
        let active = try XCTUnwrap(waitForEvent(where: isBecomeActive))
        XCTAssertEqual(active[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertEqual(rum.coralogixExporter?.getAppStateManager().isForeground, true)
        XCTAssertEqual(uploader.cxRumPayloads().filter(isBecomeActive).count, 1,
                       "one observer emits the become-active event")
    }

    func test_aChangeOfState_isWrittenToTheLiveSessionRecord() throws {
        let rum = try start()
        let exporter = try XCTUnwrap(rum.coralogixExporter)
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        exporter.getAppStateManager().enterBackground()
        exporter.sessionRecorder.waitForPendingWrites()

        XCTAssertEqual(exporter.getSessionManager().snapshotStore.record(for: sessionId)?.isForeground, false,
                       "a crash right now must find the state in its session's record")
    }

    /// Read without waiting for any write: a crash in the app's own handler comes right after.
    func test_aChangeOfState_isInTheCrashContextAtOnce() throws {
        let rum = try start()
        let state = try XCTUnwrap(rum.coralogixExporter).getAppStateManager()
        func stateInCrashContext() -> Bool? {
            (CRXCrashContext.sections[Keys.crashContextApp.rawValue] as? [String: Any])?[Keys.isForeground.rawValue] as? Bool
        }

        XCTAssertEqual(stateInCrashContext(), true)
        state.enterBackground()
        XCTAssertEqual(stateInCrashContext(), false)
        state.enterForeground()
        XCTAssertEqual(stateInCrashContext(), true)
    }

    // MARK: Helpers

    private func assertHybridEventsCarryTheStateTheyArriveIn(_ framework: SdkFramework) throws {
        let rum = try start(sdkFramework: framework)
        rum.coralogixExporter?.getAppStateManager().enterBackground()
        // The overload the React Native and Flutter bridges call for a JS / Dart error.
        rum.reportError(message: "hybrid-in-background", stackTrace: [], errorType: "Error")

        let error = try XCTUnwrap(waitForEvent { Self.errorMessage(of: $0) == "hybrid-in-background" },
                                  "\(framework): the error must be uploaded")
        XCTAssertEqual(error[Keys.isForeground.rawValue] as? Bool, false, "\(framework)")
    }

    /// What a wrapper sends when a request completes, with the state it was given at the start.
    private func reportRequest(_ path: String, startedInForeground: Bool?, to rum: CoralogixRum) {
        var dictionary: [String: Any] = [Keys.url.rawValue: "https://example.com/\(path)",
                                         Keys.host.rawValue: "example.com",
                                         Keys.method.rawValue: "GET",
                                         Keys.statusCode.rawValue: 200,
                                         Keys.schema.rawValue: "https"]
        dictionary[Keys.isForeground.rawValue] = startedInForeground
        rum.setNetworkRequestContext(dictionary: dictionary)
    }

    private func request(_ path: String) throws -> [String: Any] {
        try XCTUnwrap(waitForEvent {
            ($0[Keys.networkRequestContext.rawValue] as? [String: Any])?[Keys.url.rawValue] as? String == "https://example.com/\(path)"
        }, "request \"\(path)\" must be uploaded")
    }

    private func start(sdkFramework: SdkFramework = .swift) throws -> CoralogixRum {
        let options = CoralogixExporterOptions(coralogixDomain: .US2, userContext: nil, environment: "TEST",
                                               application: "TestApp-iOS", version: "1.0",
                                               publicKey: "test-token", ignoreUrls: [], ignoreErrors: [],
                                               labels: [:], sessionSampleRate: 100, debug: false)
        let rum = CoralogixRum(options: options, sdkFramework: sdkFramework)
        self.rum = rum
        try XCTUnwrap(rum.coralogixExporter).spanUploader = uploader
        // A known start, whatever state the simulator reports to the test runner.
        rum.coralogixExporter?.getAppStateManager().enterForeground()
        return rum
    }

    private func log(_ message: String) throws -> [String: Any] {
        try XCTUnwrap(waitForEvent { Self.logMessage(of: $0) == message }, "log \"\(message)\" must be uploaded")
    }

    private func waitForEvent(timeout: TimeInterval = 5, where matches: ([String: Any]) -> Bool) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let match = uploader.cxRumPayloads().first(where: matches) { return match }
            (OpenTelemetry.instance.tracerProvider as? TracerProviderSdk)?.forceFlush(timeout: 1)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        return nil
    }

    private static func lifeCycleType(of cxRum: [String: Any]) -> String? {
        (cxRum[Keys.lifeCycleContext.rawValue] as? [String: Any])?[Keys.eventName.rawValue] as? String
    }

    private static func logMessage(of cxRum: [String: Any]) -> String? {
        (cxRum[Keys.logContext.rawValue] as? [String: Any])?[Keys.message.rawValue] as? String
    }

    private static func errorMessage(of cxRum: [String: Any]) -> String? {
        (cxRum[Keys.errorContext.rawValue] as? [String: Any])?[Keys.errorMessage.rawValue] as? String
    }
}
