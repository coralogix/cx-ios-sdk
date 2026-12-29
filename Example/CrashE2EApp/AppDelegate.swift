//
//  AppDelegate.swift
//  CrashE2EApp
//
//  The host app the crash e2e suite drives, like Android's crash-app: it links the SDK only, so
//  the demo apps' own events and instrumentation do not get in the way. Each launch follows the
//  scenario the test passes in (`Scenario`).
//

import UIKit
// The scheduler's test hook tells when recovery's first delivery pass is over.
@testable import Coralogix
import SessionReplay

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    static private(set) var sdk: CoralogixRum?
    static private(set) var scenario = Scenario()
    /// Kept for the life of the process: a global span is ended once nothing holds it.
    static private(set) var globalSpan: CoralogixGlobalSpan?
    static var globalTraceId: String? { globalSpan?.traceId }
    /// `done` once the crashes recovery lined up have each had their first send answered (or there
    /// were none): what a test waits on before asserting that nothing was sent. Main thread only.
    static private(set) var recovery = "pending"

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let scenario = Scenario.current()
        Self.scenario = scenario
        E2EHooks.apply(scenario.hooks)

        let start = scenario.appStart.split(separator: ":", maxSplits: 1).map(String.init)
        if start[0] == "crashBeforeInit" {
            E2ECrashes.crash(start.count > 1 ? start[1] : "signal")
        }
        switch start[0] {
        case "withoutSdk":
            break
        case "initializeOffMain":
            // As React Native does: the SDK is set up on a background queue while launch goes on.
            DispatchQueue.global().async {
                let sdk = Self.initialize(scenario)
                DispatchQueue.main.async {
                    Self.sdk = sdk
                    Self.reportRecovery(of: sdk)
                }
            }
        default:
            let sdk = Self.initialize(scenario)
            Self.sdk = sdk
            Self.reportRecovery(of: sdk)
        }
        if start[0] == "crashAfterInit" {
            E2ECrashes.crash(start.count > 1 ? start[1] : "signal")
        }
        if start[0] == "hangAfterInit" {
            // On the launch's first run loop turn: before the first screen is up, never ending.
            DispatchQueue.main.async { while true { Thread.sleep(forTimeInterval: 60) } }
        }

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UINavigationController(rootViewController: HomeViewController())
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    private static func initialize(_ scenario: Scenario) -> CoralogixRum {
        var options = CoralogixExporterOptions(
            coralogixDomain: .EU2,
            environment: "e2e",
            application: "CrashE2E",
            version: scenario.appVersion,
            publicKey: "crash-e2e-key",
            ignoreErrors: scenario.ignoreErrors,
            sessionSampleRate: scenario.sessionSampleRate,
            instrumentations: [.errors: scenario.errorInstrumentation,
                               .anr: scenario.anrInstrumentation,
                               .userActions: true,
                               .custom: scenario.globalSpan,
                               .lifeCycle: false,
                               .network: false,
                               .mobileVitals: false],
            beforeSend: { event in crashBeforeSend(event, scenario.crashBeforeSend) },
            proxyUrl: scenario.proxyUrl,
            // The custom tracer, which starts a global span, needs it.
            traceParentInHeader: scenario.globalSpan ? ["enable": true] : nil,
            debug: true)
        if scenario.tracesExporter {
            options.tracesExporter = { data in
                // Crash spans carry crash_event_id among their attributes.
                let crashes = (data.jsonString?.components(separatedBy: "crash_event_id").count ?? 1) - 1
                ForwardedCrashes.add(crashes)
            }
        }
        if scenario.hybridBeforeSend {
            // A hybrid wrapper's round trip: every event it is given comes back, edited or not,
            // and a crash its beforeSend dropped comes back as a marked item.
            options.beforeSendCallBack = { events in
                HybridRoundTrip.handBack(events.compactMap { hybridAnswer(to: $0, scenario) })
            }
        }
        let sdk = CoralogixRum(options: options,
                               sdkFramework: scenario.hybridBeforeSend ? .reactNative(version: "e2e") : .swift)
        HybridRoundTrip.attach(sdk)
        if scenario.globalSpan {
            globalSpan = sdk.getCustomTracer()?.startGlobalSpan(name: "crash-e2e-global-span")
        }
        if scenario.sessionReplay {
            SessionReplay.initializeWithOptions(sessionReplayOptions: SessionReplayOptions(
                recordingType: .image, captureScale: 1, captureCompressionQuality: 0.5,
                maskText: nil, maskOnlyCreditCards: false, maskAllImages: false, autoStartSessionRecording: true))
        }
        return sdk
    }

    private static func reportRecovery(of sdk: CoralogixRum) {
        DispatchQueue.global(qos: .utility).async {
            sdk.crashDeliveryScheduler.waitUntilAnswered()
            DispatchQueue.main.async { recovery = "done" }
        }
    }

    /// What the wrapper hands back for `event`; nil for a crash it dropped that carries no span id
    /// to mark, which then does not come back.
    private static func hybridAnswer(to event: [String: Any], _ scenario: Scenario) -> [String: Any]? {
        let cxRum = (event["text"] as? [String: Any])?["cx_rum"] as? [String: Any]
        let isCrash = (cxRum?["error_context"] as? [String: Any])?["is_crash"] as? Bool == true
        guard scenario.hybridDropCrashes, isCrash else {
            return scenario.hybridEdit ? hybridEdited(event) : event
        }
        guard let spanId = cxRum?["spanId"] as? String else { return nil }
        return ["beforeSendDropped": true, "text": ["cx_rum": ["spanId": spanId]]]
    }

    private static func hybridEdited(_ event: [String: Any]) -> [String: Any] {
        if var error = event["error_context"] as? [String: Any] {
            error["error_message"] = Scenario.hybridEditedMessage
            var edited = event
            edited["error_context"] = error
            return edited
        }
        guard var text = event["text"] as? [String: Any], var cxRum = text["cx_rum"] as? [String: Any],
              var error = cxRum["error_context"] as? [String: Any] else { return event }
        error["error_message"] = Scenario.hybridEditedMessage
        cxRum["error_context"] = error
        text["cx_rum"] = cxRum
        var edited = event
        edited["text"] = text
        return edited
    }

    private static func crashBeforeSend(_ event: [String: Any], _ rule: String) -> [String: Any]? {
        guard var error = event["error_context"] as? [String: Any], error["is_crash"] as? Bool == true else {
            return event
        }
        switch rule {
        case "drop":
            return nil
        case "edit":
            error["error_message"] = Scenario.editedMessage
            var edited = event
            edited["error_context"] = error
            return edited
        default:
            return event
        }
    }
}

/// The wrapper's way back into the SDK. A stored crash is handed over as soon as the SDK is set
/// up, which can be before this app holds the instance: an answer given by then waits for it.
enum HybridRoundTrip {
    private static let lock = NSLock()
    private static var sdk: CoralogixRum?
    private static var waiting: [[[String: Any]]] = []

    static func handBack(_ events: [[String: Any]]) {
        lock.lock()
        let sdk = self.sdk
        if sdk == nil { waiting.append(events) }
        lock.unlock()
        sdk?.sendBeforeSendData(events)
    }

    static func attach(_ sdk: CoralogixRum) {
        lock.lock()
        self.sdk = sdk
        let answers = waiting
        waiting = []
        lock.unlock()
        answers.forEach { sdk.sendBeforeSendData($0) }
    }
}

/// How many crash spans `tracesExporter` received in this process, for the test to read.
enum ForwardedCrashes {
    private static let lock = NSLock()
    private static var _count = 0
    static var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    static func add(_ n: Int) { lock.lock(); _count += n; lock.unlock() }
}
