//
//  UIFrameworkTests.swift
//

import SwiftUI
import XCTest
import CoralogixInternal
@testable import Coralogix

final class UIFrameworkTests: XCTestCase {
    private var window: UIWindow?
    private let tracker = UIFrameworkTracker()

    override func tearDown() {
        window?.isHidden = true
        window = nil
        UIFrameworkTracker.shared.reset()
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        super.tearDown()
    }

    // MARK: - Detection

    func test_beforeAnyScreen_isUnknown() {
        XCTAssertNil(tracker.current)
        tracker.screenDidAppear(in: nil)
        XCTAssertNil(tracker.current)
    }

    func test_uiKitScreen() {
        show(UINavigationController(rootViewController: UIViewController()))
        XCTAssertEqual(tracker.current, .uiKit)
    }

    func test_swiftUIScreen_andAnAppsOwnSubclass() {
        show(UIHostingController(rootView: Text("a")))
        XCTAssertEqual(tracker.current, .swiftUI)

        show(UIViewController())
        XCTAssertEqual(tracker.current, .uiKit, "the value follows the screen")

        show(CheckoutScreen(rootView: Text("b")))
        XCTAssertEqual(tracker.current, .swiftUI)
    }

    func test_swiftUIInsideUIKitScreen_isSwiftUI() {
        let parent = UIViewController()
        let child = UIHostingController(rootView: Text("a"))
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        show(parent)
        XCTAssertEqual(tracker.current, .swiftUI)
    }

    func test_offScreenSwiftUITab_doesNotCount() {
        let tabs = UITabBarController()
        let hosting = UIHostingController(rootView: Text("a"))
        tabs.viewControllers = [UIViewController(), hosting]
        show(tabs)
        XCTAssertEqual(tracker.current, .uiKit)

        tabs.selectedIndex = 1
        window?.layoutIfNeeded()
        tracker.screenDidAppear(in: window)
        XCTAssertEqual(tracker.current, .swiftUI)
    }

    func test_screenAlreadyShowingWhenTheSdkStarts_isRead() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = UIHostingController(rootView: Text("a"))
        self.window = window
        tracker.readScreenAlreadyShowing(in: window)
        XCTAssertNil(tracker.current, "not on screen yet: its appearance will set the value")

        window.isHidden = false
        window.layoutIfNeeded()
        tracker.readScreenAlreadyShowing(in: window)
        XCTAssertEqual(tracker.current, .swiftUI)
    }

    // MARK: - Payload

    func test_payload_carriesTheStampedValue_inMobileSdk() throws {
        let sdk = try mobileSdk(stamped: "swiftui")
        XCTAssertEqual(sdk[Keys.uiFramework.rawValue] as? String, "swiftui")
        XCTAssertEqual(sdk[Keys.framework.rawValue] as? String, "swift", "control: the siblings are still there")
    }

    func test_payload_leavesOutAnUnknownValue_evenWhenTheLiveOneIsKnown() throws {
        show(UIViewController(), in: .shared)
        XCTAssertEqual(UIFrameworkTracker.shared.current, .uiKit)
        let sdk = try mobileSdk(stamped: nil)
        XCTAssertFalse(sdk.keys.contains(Keys.uiFramework.rawValue))
        XCTAssertEqual(sdk[Keys.framework.rawValue] as? String, "swift")
    }

    func test_hybridApp_reportsNone() {
        show(UIViewController(), in: .shared)
        XCTAssertEqual(CoralogixRum.currentUIFramework, "uikit")
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .flutter(version: "1.0.0"))
        XCTAssertNil(CoralogixRum.currentUIFramework)
    }

    // MARK: - Helpers

    private final class CheckoutScreen: UIHostingController<Text> {}

    private func show(_ controller: UIViewController, in tracker: UIFrameworkTracker? = nil) {
        window?.isHidden = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
        (tracker ?? self.tracker).screenDidAppear(in: window)
    }

    private func mobileSdk(stamped uiFramework: String?) throws -> [String: Any] {
        var attributes: [String: Any] = [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue(CoralogixEventType.log.rawValue),
            Keys.source.rawValue: AttributeValue("code"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)
        ]
        if let uiFramework { attributes[Keys.spanUIFramework.rawValue] = AttributeValue.string(uiFramework) }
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
        var payload = CxRumPayloadBuilder(rum: try XCTUnwrap(builder.build()), viewManager: viewManager)
        return try XCTUnwrap(payload.build()[Keys.mobileSdk.rawValue] as? [String: Any])
    }
}

// MARK: - End to end

final class UIFrameworkEventTests: XCTestCase {
    private var rum: CoralogixRum?
    private var window: UIWindow?
    private let uploader = CapturingSpanUploader()

    override func tearDownWithError() throws {
        rum?.shutdown()
        rum = nil
        window?.isHidden = true
        window = nil
        UIFrameworkTracker.shared.reset()
        CoralogixRum.isInitialized = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func test_event_takesTheScreenItWasMadeOn_notTheOneShowingWhenItIsSent() throws {
        let rum = try start()
        rum.log(severity: .info, message: "before-any-screen")
        show(UIViewController())
        rum.log(severity: .info, message: "on-uikit")
        show(UIHostingController(rootView: Text("a")))
        rum.log(severity: .info, message: "on-swiftui")

        XCTAssertFalse(try mobileSdk(ofLog: "before-any-screen").keys.contains(Keys.uiFramework.rawValue))
        XCTAssertEqual(try mobileSdk(ofLog: "on-uikit")[Keys.uiFramework.rawValue] as? String, "uikit")
        XCTAssertEqual(try mobileSdk(ofLog: "on-swiftui")[Keys.uiFramework.rawValue] as? String, "swiftui")
    }

    func test_networkSpan_takesTheScreenAtRequestStart() throws {
        let rum = try start()
        show(UIHostingController(rootView: Text("a")))
        let builder = rum.tracerProvider().spanBuilder(spanName: "network")
        let url = try XCTUnwrap(URL(string: "https://example.com/start"))
        CoralogixRum.spanCustomizationStatic(request: URLRequest(url: url), spanBuilder: builder)
        show(UIViewController())
        let span = builder.startSpan()
        defer { span.end() }

        let attributes = try XCTUnwrap((span as? any ReadableSpan)?.toSpanData().attributes)
        XCTAssertEqual(attributes[Keys.spanUIFramework.rawValue]?.description, "swiftui")
    }

    private func show(_ controller: UIViewController) {
        window?.isHidden = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
        UIFrameworkTracker.shared.screenDidAppear(in: window)
    }

    private func start() throws -> CoralogixRum {
        let options = CoralogixExporterOptions(coralogixDomain: .US2, userContext: nil, environment: "TEST",
                                               application: "TestApp-iOS", version: "1.0",
                                               publicKey: "test-token", ignoreUrls: [], ignoreErrors: [],
                                               labels: [:], sessionSampleRate: 100, debug: false)
        let rum = CoralogixRum(options: options, sdkFramework: .swift)
        self.rum = rum
        try XCTUnwrap(rum.coralogixExporter).spanUploader = uploader
        UIFrameworkTracker.shared.reset()
        return rum
    }

    private func mobileSdk(ofLog message: String) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let event = uploader.cxRumPayloads().first {
                ($0[Keys.logContext.rawValue] as? [String: Any])?[Keys.message.rawValue] as? String == message
            }
            if let event { return try XCTUnwrap(event[Keys.mobileSdk.rawValue] as? [String: Any]) }
            (OpenTelemetry.instance.tracerProvider as? TracerProviderSdk)?.forceFlush(timeout: 1)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        return try XCTUnwrap(nil as [String: Any]?, "log \"\(message)\" must be uploaded")
    }
}
