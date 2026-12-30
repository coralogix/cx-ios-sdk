//
//  IsForegroundTests.swift
//  CoralogixRumTests
//

import XCTest
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif
@testable import Coralogix

// MARK: - AppStateManager

final class AppStateManagerTests: XCTestCase {

    func test_transitions_reportEachState_andNotifyOncePerChange() {
        let sut = AppStateManager(readers: .init(liveState: { true }, hasApplication: { true }))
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
        let sut = try makeOffTheMainThread(liveState: { false }, lastKnownState: { true })
        XCTAssertEqual(sut.isForeground, true, "the init event must not wait for the main thread")
    }

    func test_madeOffTheMainThread_withNothingKnown_waitsForTheMainThreadRead() throws {
        let sut = try makeOffTheMainThread(liveState: { true }, lastKnownState: { nil })
        XCTAssertNil(sut.isForeground, "applicationState can only be read on the main thread")

        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(sut.isForeground, true, "the read scheduled on the main thread fills the state")
    }

    func test_madeOffTheMainThread_aTransitionBeforeTheInitialRead_wins() throws {
        let sut = try makeOffTheMainThread(liveState: { true }, lastKnownState: { nil })
        sut.enterBackground()

        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(sut.isForeground, false, "the initial read only fills an unknown state")
    }

    /// A SwiftUI app starts the SDK in `App.init()`, before `UIApplication` exists. The system may
    /// have started the process, and the user open it later, before any transition arrives.
    func test_madeBeforeTheApplicationExists_followsWhoeverStartedTheProcess_untilTheFirstTransition() {
        var launchState: Bool? = false
        let sut = AppStateManager(readers: .init(liveState: { true }, hasApplication: { false },
                                                 launchState: { launchState }))

        XCTAssertEqual(sut.isForeground, false, "started by the system")
        launchState = true
        XCTAssertEqual(sut.isForeground, true, "the user opened it since")
        launchState = nil
        XCTAssertNil(sut.isForeground, "nothing tells")
        sut.enterBackground()
        launchState = true
        XCTAssertEqual(sut.isForeground, false, "a transition knows better")
    }

    func test_forget_leavesTheStateUnknownForGood_andSaysSo() {
        let sut = AppStateManager(readers: .init(hasApplication: { false }, launchState: { true }))
        var reported: [Bool?] = []
        sut.onChange = { [unowned sut] in reported.append(sut.isForeground) }

        sut.forget()
        sut.enterForeground()
        sut.enterBackground()

        XCTAssertNil(sut.isForeground)
        XCTAssertEqual(reported, [nil], "a late transition is not a change")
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
    /// The app left the screen after the state was read and before the observers could reach it.
    func test_catchUp_offTheMainThread_takesATransitionNoObserverSaw() throws {
        var known = true
        let sut = try makeOffTheMainThread(liveState: { nil }, lastKnownState: { known })
        known = false
        XCTAssertEqual(sut.isForeground, true, "precondition: the change was missed")

        offTheMainThread { sut.catchUp() }

        XCTAssertEqual(sut.isForeground, false)
    }

    /// The scene left, and the application notification has not been posted yet.
    func test_catchUp_keepsATransitionThatAlreadyArrived() throws {
        let sut = try makeOffTheMainThread(liveState: { nil }, lastKnownState: { true })
        sut.enterBackground()

        offTheMainThread { sut.catchUp() }

        XCTAssertEqual(sut.isForeground, false)
    }

    func test_catchUp_withNothingToRead_keepsTheState() throws {
        var known: Bool? = true
        let sut = try makeOffTheMainThread(liveState: { nil }, lastKnownState: { known })
        known = nil

        offTheMainThread { sut.catchUp() }

        XCTAssertEqual(sut.isForeground, true)
    }

    private func offTheMainThread(_ work: @escaping () -> Void) {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { work(); done.signal() }
        done.wait()
    }

    private func makeOffTheMainThread(liveState: @escaping () -> Bool?,
                                      lastKnownState: @escaping () -> Bool?) throws -> AppStateManager {
        var made: AppStateManager?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            made = AppStateManager(readers: .init(liveState: liveState, lastKnownState: lastKnownState))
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

/// A scene the test drives. UIKit alone can build a real one, so this one never went through an
/// initializer and must not be deallocated: `make` keeps every scene it hands out.
private final class StubScene: UIScene {
    private static var kept: [Unmanaged<StubScene>] = []
    private var stubDelegate: UISceneDelegate?
    private var stubState: UIScene.ActivationState = .unattached

    override var delegate: UISceneDelegate? {
        get { stubDelegate }
        set { stubDelegate = newValue }
    }
    override var activationState: UIScene.ActivationState { stubState }

    static func make(delegate: UISceneDelegate? = nil, state: UIScene.ActivationState) throws -> StubScene {
        let scene = try XCTUnwrap(class_createInstance(StubScene.self, 0) as? StubScene)
        kept.append(.passRetained(scene))
        scene.stubDelegate = delegate
        scene.stubState = state
        return scene
    }
}

/// The app's scene delegate: it only logs, as a customer's handler would.
private final class LoggingSceneDelegate: NSObject, UISceneDelegate {
    var onHandler: ((String) -> Void)?

    func sceneWillEnterForeground(_ scene: UIScene) { onHandler?("return") }
    func sceneDidEnterBackground(_ scene: UIScene) { onHandler?("leave") }
}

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

    func test_aSceneThatConnects_reportsTheNewStateInItsOwnHandlers() throws {
        let rum = try start()
        let (scene, delegate) = try makeScene(of: rum)

        NotificationCenter.default.post(name: UIScene.willConnectNotification, object: scene)

        try assertHandlersReportTheNewState(delegate, scene)
    }

    /// React Native and Flutter start the SDK when the scene is already there.
    func test_aSceneThatConnectedBeforeTheSdk_reportsTheNewStateInItsOwnHandlers() throws {
        let rum = try start()
        let (scene, delegate) = try makeScene(of: rum)
        NotificationCenter.default.removeObserver(rum)
        rum.connectedScenes = { [scene] }

        rum.initializeAppStateObservers()

        try assertHandlersReportTheNewState(delegate, scene)
    }

    func test_oneWindowOfSeveralLeaving_keepsTheAppInForeground() throws {
        let rum = try start()
        let state = try XCTUnwrap(rum.coralogixExporter).getAppStateManager()
        let left = try StubScene.make(state: .background)
        let onScreen = try StubScene.make(state: .foregroundActive)

        rum.connectedScenes = { [left, onScreen] }
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: left)
        XCTAssertEqual(state.isForeground, true)

        rum.connectedScenes = { [left] }
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: left)
        XCTAssertEqual(state.isForeground, false, "the last window left")
    }

    /// The crash reporter outlives the SDK, so a later crash must not carry the last state seen.
    func test_afterShutdown_theStateIsUnknown_andSceneChangesNoLongerReachTheSdk() throws {
        let rum = try start()
        let state = try XCTUnwrap(rum.coralogixExporter).getAppStateManager()
        XCTAssertEqual(try crashContextApp()[Keys.isForeground.rawValue] as? Bool, true)
        rum.shutdown()

        for name in [Notification.Name.cxSceneDidEnterBackground, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.post(name: name, object: nil)
        }

        XCTAssertNil(state.isForeground)
        XCTAssertTrue(try crashContextApp().isEmpty)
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

    func test_aSessionThatChangesInTheBackground_keepsTheState() throws {
        let rum = try start()
        let sessions = try XCTUnwrap(rum.sessionManager)
        let changes: [(name: String, change: () -> Void)] = [
            ("reset", { rum.createNewSession() }),
            ("max-session", { sessions.sessionMetadata?.sessionCreationDate = Date().timeIntervalSince1970 - 2 * 60 * 60 })
        ]
        for (name, change) in changes {
            let before = try XCTUnwrap(sessions.getSessionMetadata()?.sessionId)
            leave()
            change()
            rum.log(severity: .info, message: "\(name)-in-background")
            comeBack()
            rum.log(severity: .info, message: "\(name)-returned")

            let away = try log("\(name)-in-background")
            let returned = try log("\(name)-returned")
            XCTAssertEqual(away[Keys.isForeground.rawValue] as? Bool, false, name)
            XCTAssertEqual(returned[Keys.isForeground.rawValue] as? Bool, true, name)
            XCTAssertNotEqual(sessionId(of: away), before, name)
            XCTAssertEqual(sessionId(of: away), sessionId(of: returned), name)
        }
    }

    func test_returningAfterTheIdleTime_startsANewSessionInTheForeground() throws {
        let rum = try start()
        let sessions = try XCTUnwrap(rum.sessionManager)
        let before = try XCTUnwrap(sessions.getSessionMetadata()?.sessionId)
        leave()
        sessions.lastActivity = Date().addingTimeInterval(-16 * 60)

        comeBack()
        rum.log(severity: .info, message: "returned")

        let returned = try log("returned")
        XCTAssertEqual(returned[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertNotEqual(sessionId(of: returned), before)
    }

    /// The session a background event starts is not idle, yet it is not the user's: the return starts its own.
    func test_returningAfterABackgroundEventStartedASession_startsANewSession() throws {
        let rum = try start()
        let sessions = try XCTUnwrap(rum.sessionManager)
        let before = try XCTUnwrap(sessions.getSessionMetadata()?.sessionId)
        leave()
        let anHourAgo = Date().addingTimeInterval(-61 * 60)
        sessions.sessionMetadata?.sessionCreationDate = anHourAgo.timeIntervalSince1970
        sessions.lastActivity = anHourAgo
        sessions.userLastSeen = anHourAgo
        rum.log(severity: .info, message: "while-away")
        let startedMeanwhile = try XCTUnwrap(sessions.getSessionMetadata()?.sessionId)
        XCTAssertNotEqual(startedMeanwhile, before, "control: the background event started a session")
        XCTAssertFalse(sessions.isIdle, "control: a new session starts not idle")

        comeBack()
        rum.log(severity: .info, message: "returned")

        XCTAssertEqual(sessionId(of: try log("while-away")), startedMeanwhile)
        let returned = try log("returned")
        XCTAssertNotEqual(sessionId(of: returned), startedMeanwhile)
        XCTAssertEqual(returned[Keys.isForeground.rawValue] as? Bool, true)
        let current = sessions.getSessionMetadata()?.sessionId
        XCTAssertEqual(sessionId(of: returned), current)
        sessions.updateActivityTime()
        XCTAssertEqual(sessions.getSessionMetadata()?.sessionId, current, "one return starts one session")
    }

    func test_samplingThatChangesInTheBackground_keepsTheState() throws {
        let rum = try start()
        let sessions = try XCTUnwrap(rum.sessionManager)
        leave()
        sessions.samplingRoller = { false }
        rum.createNewSession()
        rum.log(severity: .info, message: "sampled-out")
        sessions.samplingRoller = { true }
        rum.createNewSession()
        rum.log(severity: .info, message: "sampled-in-again")
        comeBack()
        rum.log(severity: .info, message: "returned")

        XCTAssertEqual(try log("sampled-in-again")[Keys.isForeground.rawValue] as? Bool, false)
        XCTAssertEqual(try log("returned")[Keys.isForeground.rawValue] as? Bool, true)
        XCTAssertFalse(uploader.cxRumPayloads().contains { Self.logMessage(of: $0) == "sampled-out" },
                       "control: the session in between was sampled out")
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
        func stateInCrashContext() throws -> Bool? { try crashContextApp()[Keys.isForeground.rawValue] as? Bool }

        XCTAssertEqual(try stateInCrashContext(), true)
        state.enterBackground()
        XCTAssertEqual(try stateInCrashContext(), false)
        state.enterForeground()
        XCTAssertEqual(try stateInCrashContext(), true)
    }

    // MARK: Helpers

    /// What a crash right now would say about the app.
    private func crashContextApp() throws -> [String: Any] {
        try XCTUnwrap(CRXCrashContext.sections[Keys.crashContextApp.rawValue] as? [String: Any])
    }

    /// A scene whose delegate logs through the SDK. The class's handlers go back to the originals
    /// when the test ends, as the hook changes them for the whole process.
    private func makeScene(of rum: CoralogixRum) throws -> (scene: StubScene, delegate: LoggingSceneDelegate) {
        let originals = try [#selector(UISceneDelegate.sceneWillEnterForeground(_:)),
                             #selector(UISceneDelegate.sceneDidEnterBackground(_:))].map { selector in
            let method = try XCTUnwrap(class_getInstanceMethod(LoggingSceneDelegate.self, selector))
            return (method: method, implementation: method_getImplementation(method))
        }
        addTeardownBlock {
            originals.forEach { method_setImplementation($0.method, $0.implementation) }
            SceneDelegateHook.forgetHookedMethodsForTesting()
        }
        let delegate = LoggingSceneDelegate()
        delegate.onHandler = { [weak rum] in rum?.log(severity: .info, message: $0) }
        return (try StubScene.make(delegate: delegate, state: .background), delegate)
    }

    /// Calls the handlers alone, as UIKit does before it posts any notification.
    private func assertHandlersReportTheNewState(_ delegate: LoggingSceneDelegate, _ scene: StubScene) throws {
        delegate.perform(#selector(UISceneDelegate.sceneDidEnterBackground(_:)), with: scene)
        delegate.perform(#selector(UISceneDelegate.sceneWillEnterForeground(_:)), with: scene)

        XCTAssertEqual(try log("leave")[Keys.isForeground.rawValue] as? Bool, false)
        XCTAssertEqual(try log("return")[Keys.isForeground.rawValue] as? Bool, true)
    }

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

    private func leave() {
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    private func comeBack() {
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    private func sessionId(of cxRum: [String: Any]) -> String? {
        (cxRum[Keys.sessionContext.rawValue] as? [String: Any])?[Keys.sessionId.rawValue] as? String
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
