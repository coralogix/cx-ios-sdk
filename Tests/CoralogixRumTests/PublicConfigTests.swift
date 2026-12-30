//
//  PublicConfigTests.swift
//  Coralogix-Rum-Tests
//
//  The app can read the configuration the live SDK runs with, without ever seeing a secret.
//
//  CONTRACT these tests pin (the only new symbols; nothing else may be added to the public surface):
//
//    public struct CoralogixRumConfig            — a NEW value type, never `CoralogixExporterOptions`.
//        Every field is a `public let` stored property named exactly as the option it copies:
//        application, version, environment: String; debug: Bool; sessionSampleRate: Int (0–100);
//        excludeFromSampling: Set<ExcludableInstrumentation>; alwaysTrackSessionsWithErrors: Bool;
//        onlyWithErrorConfig: SessionWithErrorConfig;
//        instrumentations: [CoralogixExporterOptions.InstrumentationType: Bool]?  (as given; nil = all on);
//        mobileVitals: [CoralogixExporterOptions.MobileVitalsType: Bool]?           (as given; nil = all on);
//        ignoreUrls, ignoreErrors: [String]?; collectIPData: Bool; traceParentInHeader: [String: Any]?;
//        networkExtraConfig: [NetworkCaptureRule]?  (the rules as given: header NAMES only);
//        urlMasking: UrlMaskingOptions; enableSwizzling: Bool.
//        It has NO stored property for publicKey, coralogixDomain, proxyUrl, userContext, labels, or any
//        callback (beforeSend, beforeSendCallBack, tracesExporter, shouldSendText, resolveTargetName,
//        shouldInstrumentNetworkRequest), so neither its description nor a `dump` can print one.
//
//    public static func CoralogixRum.getConfig() -> CoralogixRumConfig?
//        Plain public (not SPI). A fresh copy of the LIVE instance's current options on every call
//        (so `setApplicationContext` shows up in the next call, never in a copy already handed out).
//        nil before any init, after `shutdown()`, and after an init that failed (no live instance).
//        Takes `liveInstanceLock` at most briefly and never `lifecycleLock`; nothing in the SDK calls it
//        while holding `liveInstanceLock` (NSLock is not reentrant).
//
//  This file imports the module WITHOUT `@testable`: it also guards that the API is plain public.
//

import XCTest
import Foundation
import Coralogix

final class PublicConfigTests: XCTestCase {

    private static let fakeKey = "cxtp_SEEDED_FAKE_PUBLIC_KEY_9f3a"
    private static let fakeProxy = "https://seeded-proxy.example.invalid/forward"
    private static let fakeEmail = "seeded.user@example.invalid"
    private static let fakeLabel = "seeded-label-value-77c1"
    private static let domain = CoralogixDomain.EU2

    private var rums: [CoralogixRum] = []

    override func setUp() {
        super.setUp()
        Self.resetSdk()
    }

    override func tearDown() {
        rums.reversed().forEach { $0.shutdown() }
        rums = []
        Self.resetSdk()
        super.tearDown()
    }

    // MARK: - When there is a config

    func testAfterInit_everyExposedFieldHasTheValueTheAppGave() throws {
        start(Self.fullOptions())

        let config = try XCTUnwrap(CoralogixRum.getConfig(), "a live SDK has a config")

        XCTAssertEqual(config.application, "ConfigApp")
        XCTAssertEqual(config.version, "4.5.6")
        XCTAssertEqual(config.environment, "staging-env")
        XCTAssertTrue(config.debug)
        XCTAssertEqual(config.sessionSampleRate, 77)
        XCTAssertEqual(config.excludeFromSampling, [.errors, .logs])
        XCTAssertTrue(config.alwaysTrackSessionsWithErrors)
        XCTAssertTrue(config.onlyWithErrorConfig.enable)
        XCTAssertEqual(config.onlyWithErrorConfig.maxRumEvents, 1234)
        XCTAssertEqual(config.onlyWithErrorConfig.instrumentationsToSend, [.network])
        XCTAssertEqual(config.instrumentations, [.anr: false, .lifeCycle: false])
        XCTAssertEqual(config.mobileVitals, [.cpuDetector: false])
        XCTAssertEqual(config.ignoreUrls, ["https://ignored.example.invalid"])
        XCTAssertEqual(config.ignoreErrors, ["IgnoredError"])
        XCTAssertFalse(config.collectIPData)
        XCTAssertEqual(config.traceParentInHeader.map { NSDictionary(dictionary: $0) },
                       NSDictionary(dictionary: Self.traceParent))
        XCTAssertFalse(config.enableSwizzling)

        let rules = try XCTUnwrap(config.networkExtraConfig)
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules.first?.reqHeaders, ["Authorization", "X-Request-Id"])
        XCTAssertEqual(rules.first?.resHeaders, ["Set-Cookie"])
        XCTAssertEqual(rules.first?.collectReqPayload, true)
        XCTAssertEqual(rules.first?.collectResPayload, false)

        XCTAssertEqual(config.urlMasking.mode, .maskAll)
        XCTAssertEqual(config.urlMasking.params.count, 1)
        guard case .name(let param)? = config.urlMasking.params.first else {
            return XCTFail("the extra masked parameter is kept as a name")
        }
        XCTAssertEqual(param, "tenant_id")
    }

    func testOptionsLeftAtTheirDefaults_readBackAsTheDefaults() throws {
        start(Self.plainOptions(application: "Defaults"))

        let config = try XCTUnwrap(CoralogixRum.getConfig())

        XCTAssertFalse(config.debug)
        XCTAssertEqual(config.sessionSampleRate, 100)
        XCTAssertEqual(config.excludeFromSampling, [])
        XCTAssertFalse(config.alwaysTrackSessionsWithErrors)
        XCTAssertFalse(config.onlyWithErrorConfig.enable)
        XCTAssertNil(config.instrumentations, "nil means every instrumentation is on")
        XCTAssertNil(config.mobileVitals)
        XCTAssertNil(config.ignoreUrls)
        XCTAssertNil(config.ignoreErrors)
        XCTAssertTrue(config.collectIPData)
        XCTAssertNil(config.traceParentInHeader)
        XCTAssertNil(config.networkExtraConfig)
        XCTAssertEqual(config.urlMasking.mode, .mask)
        XCTAssertTrue(config.urlMasking.params.isEmpty)
        XCTAssertTrue(config.enableSwizzling)
    }

    func testAfterReInit_theConfigIsTheNewInits() throws {
        start(Self.plainOptions(application: "First")).shutdown()
        start(Self.plainOptions(application: "Second"))

        let config = try XCTUnwrap(CoralogixRum.getConfig())
        XCTAssertEqual(config.application, "Second")
    }

    // MARK: - When there is none

    func testBeforeAnyInit_thereIsNoConfig() {
        XCTAssertNil(CoralogixRum.getConfig(), "nothing is live before init")

        start(Self.plainOptions(application: "Control"))
        XCTAssertNotNil(CoralogixRum.getConfig(), "control: the same call sees a live SDK")
    }

    func testAfterShutdown_thereIsNoConfig() {
        let rum = start(Self.plainOptions(application: "Stopping"))
        XCTAssertNotNil(CoralogixRum.getConfig(), "control: the live SDK has a config")

        rum.shutdown()

        XCTAssertNil(CoralogixRum.getConfig(), "a shut-down SDK has no config")
    }

    func testAfterAFailedInit_thereIsNoConfig() {
        // An init without a session manager stops early and never becomes the live SDK.
        rums.append(CoralogixRum(options: Self.fullOptions(), sessionManager: nil))

        XCTAssertNil(CoralogixRum.getConfig(), "a failed init leaves nothing live")

        start(Self.plainOptions(application: "Control"))
        XCTAssertEqual(CoralogixRum.getConfig()?.application, "Control", "control: a good init after it is seen")
    }

    func testASecondInitWhileLive_isIgnored_theConfigStaysTheLiveInits() throws {
        start(Self.plainOptions(application: "Live"))
        start(Self.fullOptions()) // ignored: another SDK is live

        let config = try XCTUnwrap(CoralogixRum.getConfig())
        XCTAssertEqual(config.application, "Live", "only the live init's options are reported")
        XCTAssertNil(config.networkExtraConfig)
    }

    // MARK: - Nothing secret

    func testTheConfigTypeHasNoSecretOrCallbackField() throws {
        start(Self.fullOptions())
        let config = try XCTUnwrap(CoralogixRum.getConfig())

        let fields = Set(Mirror(reflecting: config).children.compactMap(\.label))
        let forbidden: Set<String> = ["publicKey", "coralogixDomain", "proxyUrl", "userContext", "labels",
                                      "beforeSend", "beforeSendCallBack", "tracesExporter", "shouldSendText",
                                      "resolveTargetName", "shouldInstrumentNetworkRequest", "sdkSampler"]
        XCTAssertEqual(fields.intersection(forbidden), [], "the type stores none of these")
        XCTAssertEqual(fields, Self.exposedFields, "the type stores exactly the exposed fields")
        // A custom Mirror could hide a stored secret from the two checks above, and from dump.
        XCTAssertFalse((config as Any) is CustomReflectable, "the Mirror shows the real stored fields")

        // Read-only: from outside the module, no field can be written (`let`, not `var`/`private(set)` misuse).
        let writable: [String: Bool] = [
            "application": Self.isWritable(\.application), "version": Self.isWritable(\.version),
            "environment": Self.isWritable(\.environment), "debug": Self.isWritable(\.debug),
            "sessionSampleRate": Self.isWritable(\.sessionSampleRate),
            "excludeFromSampling": Self.isWritable(\.excludeFromSampling),
            "alwaysTrackSessionsWithErrors": Self.isWritable(\.alwaysTrackSessionsWithErrors),
            "onlyWithErrorConfig": Self.isWritable(\.onlyWithErrorConfig),
            "instrumentations": Self.isWritable(\.instrumentations), "mobileVitals": Self.isWritable(\.mobileVitals),
            "ignoreUrls": Self.isWritable(\.ignoreUrls), "ignoreErrors": Self.isWritable(\.ignoreErrors),
            "collectIPData": Self.isWritable(\.collectIPData),
            "traceParentInHeader": Self.isWritable(\.traceParentInHeader),
            "networkExtraConfig": Self.isWritable(\.networkExtraConfig), "urlMasking": Self.isWritable(\.urlMasking),
            "enableSwizzling": Self.isWritable(\.enableSwizzling),
        ]
        XCTAssertEqual(Set(writable.keys), Self.exposedFields)
        XCTAssertEqual(writable.filter(\.value).map(\.key), [], "these fields can be written by the app")
    }

    private static func isWritable<V>(_ path: KeyPath<CoralogixRumConfig, V>) -> Bool {
        path is WritableKeyPath<CoralogixRumConfig, V>
    }

    func testDescriptionsAndDumpNeverShowASecret() throws {
        start(Self.fullOptions())
        let config = try XCTUnwrap(CoralogixRum.getConfig())

        var dumped = ""
        dump(config, to: &dumped)
        let renderings = ["description": String(describing: config),
                          "debugDescription": String(reflecting: config),
                          "dump": dumped]
        let secrets = [Self.fakeKey, Self.fakeProxy, "seeded-proxy", Self.fakeEmail, Self.fakeLabel,
                       Self.domain.rawValue, "rum-ingress-coralogix"]
        for (name, text) in renderings {
            XCTAssertTrue(text.contains("ConfigApp"), "\(name) shows the config itself: \(text)")
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "\(name) leaks \(secret)")
            }
        }
    }

    func testNetworkCaptureRules_showHeaderNamesOnly() throws {
        start(Self.fullOptions())
        let config = try XCTUnwrap(CoralogixRum.getConfig())

        var dumped = ""
        dump(config.networkExtraConfig as Any, to: &dumped)
        for name in ["Authorization", "X-Request-Id", "Set-Cookie"] {
            XCTAssertTrue(dumped.contains(name), "the header name \(name) is visible")
        }
        // The only values the app put anywhere in the options are the secrets: none reaches the rules.
        for secret in [Self.fakeKey, Self.fakeEmail, Self.fakeLabel] {
            XCTAssertFalse(dumped.contains(secret))
        }
    }

    // MARK: - Read-only

    func testAConfigAlreadyHandedOut_doesNotFollowLaterChanges_aNewCallDoes() throws {
        let rum = start(Self.plainOptions(application: "Before"))
        let earlier = try XCTUnwrap(CoralogixRum.getConfig())

        rum.setApplicationContext(application: "After", version: "2.0")

        XCTAssertEqual(earlier.application, "Before", "a copy, not a live view")
        XCTAssertEqual(earlier.version, "1.0")
        let later = try XCTUnwrap(CoralogixRum.getConfig())
        XCTAssertEqual(later.application, "After", "each call reads the live options")
        XCTAssertEqual(later.version, "2.0")
    }

    func testChangingACopiedValue_doesNotChangeTheLiveConfig() throws {
        start(Self.fullOptions())
        var masking = try XCTUnwrap(CoralogixRum.getConfig()).urlMasking
        masking.mode = .dropQuery
        masking.params.append("extra")

        let again = try XCTUnwrap(CoralogixRum.getConfig())
        XCTAssertEqual(again.urlMasking.mode, .maskAll)
        XCTAssertEqual(again.urlMasking.params.count, 1)
    }

    func testChangingANestedTraceParentValue_doesNotChangeTheLiveConfig() throws {
        let liveUrls = NSMutableArray(array: ["https://traced.example.invalid"])
        start(CoralogixExporterOptions(coralogixDomain: .US2, environment: "test", application: "Trace",
                                       version: "1.0", publicKey: Self.fakeKey,
                                       traceParentInHeader: ["enable": true,
                                                             "options": ["allowedTracingUrls": liveUrls]]))
        let options = try XCTUnwrap(CoralogixRum.getConfig()?.traceParentInHeader?["options"] as? [String: Any])

        (options["allowedTracingUrls"] as? NSMutableArray)?.add("https://added.example.invalid")

        XCTAssertEqual(liveUrls.count, 1, "the copy shared a nested value with the live options")
    }

    // MARK: - Locking

    /// getConfig must never wait on init or shutdown, and init/shutdown must never wait on it.
    func testGetConfigRacingInitAndShutdown_neverDeadlocks() {
        let done = expectation(description: "lifecycle loop")
        let reading = expectation(description: "reader")
        let stop = NSLock()
        var stopped = false
        var wrong: [String] = []

        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                stop.lock(); let isStopped = stopped; stop.unlock()
                if isStopped { break }
                if let app = CoralogixRum.getConfig()?.application, !app.hasPrefix("Loop") {
                    stop.lock(); wrong.append(app); stop.unlock()
                }
            }
            reading.fulfill()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            for i in 0..<15 {
                let rum = CoralogixRum(options: Self.plainOptions(application: "Loop\(i)"))
                if CoralogixRum.getConfig()?.application != "Loop\(i)" {
                    stop.lock(); wrong.append("missing after init \(i)"); stop.unlock()
                }
                rum.setApplicationContext(application: "Loop\(i)-renamed", version: "1.0")
                rum.shutdown()
                if CoralogixRum.getConfig() != nil {
                    stop.lock(); wrong.append("present after shutdown \(i)"); stop.unlock()
                }
            }
            stop.lock(); stopped = true; stop.unlock()
            done.fulfill()
        }

        wait(for: [done, reading], timeout: 60)
        stop.lock(); defer { stop.unlock() }
        XCTAssertEqual(wrong, [])
    }

    /// getConfig never takes the init/shutdown lock: it answers while an init is still starting.
    func testGetConfig_doesNotWaitForAnInitInProgress() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let initDone = expectation(description: "blocked init finished")
        DispatchQueue.global(qos: .userInitiated).async {
            // The session-manager factory runs inside init, under the lifecycle lock; it parks there.
            _ = CoralogixRum(options: Self.plainOptions(application: "Starting"),
                             sessionManager: { () -> SessionManager? in
                                 entered.signal(); release.wait(); return nil
                             }())
            initDone.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success, "the init reached its session manager")

        let read = expectation(description: "getConfig returned")
        let readLock = NSLock()
        var seen: String?
        DispatchQueue.global(qos: .userInitiated).async {
            let app = CoralogixRum.getConfig()?.application
            readLock.lock(); seen = app; readLock.unlock()
            read.fulfill()
        }
        let result = XCTWaiter().wait(for: [read], timeout: 2)
        release.signal()
        XCTAssertEqual(result, .completed, "getConfig waited for an init in progress")
        wait(for: [initDone], timeout: 10)
        readLock.lock(); XCTAssertNil(seen, "nothing is live while an init is still starting"); readLock.unlock()

        start(Self.plainOptions(application: "Control"))
        XCTAssertEqual(CoralogixRum.getConfig()?.application, "Control", "control: a good init after it is seen")
    }

    // MARK: - Helpers

    private static let exposedFields: Set<String> = [
        "application", "version", "environment", "debug", "sessionSampleRate", "excludeFromSampling",
        "alwaysTrackSessionsWithErrors", "onlyWithErrorConfig", "instrumentations", "mobileVitals",
        "ignoreUrls", "ignoreErrors", "collectIPData", "traceParentInHeader", "networkExtraConfig",
        "urlMasking", "enableSwizzling"
    ]

    private static let traceParent: [String: Any] = [
        "enable": true,
        "options": ["allowedTracingUrls": ["https://api.example.invalid"]]
    ]

    @discardableResult
    private func start(_ options: CoralogixExporterOptions) -> CoralogixRum {
        let rum = CoralogixRum(options: options)
        rums.append(rum)
        return rum
    }

    /// An SDK another test left live would answer getConfig: one init + shutdown clears it.
    private static func resetSdk() {
        CoralogixRum(options: plainOptions(application: "Reset")).shutdown()
    }

    private static func plainOptions(application: String) -> CoralogixExporterOptions {
        CoralogixExporterOptions(coralogixDomain: .US2, environment: "test", application: application,
                                 version: "1.0", publicKey: fakeKey)
    }

    private static func fullOptions() -> CoralogixExporterOptions {
        CoralogixExporterOptions(
            coralogixDomain: domain,
            userContext: UserContext(userId: "seeded-user", userName: "Seeded", userEmail: fakeEmail,
                                     userMetadata: ["note": fakeLabel]),
            environment: "staging-env",
            application: "ConfigApp",
            version: "4.5.6",
            publicKey: fakeKey,
            ignoreUrls: ["https://ignored.example.invalid"],
            ignoreErrors: ["IgnoredError"],
            labels: ["secret-label": fakeLabel],
            sessionSampleRate: 77,
            excludeFromSampling: [.errors, .logs],
            alwaysTrackSessionsWithErrors: true,
            onlyWithErrorConfig: SessionWithErrorConfig(enable: true, maxRumEvents: 1234,
                                                        instrumentationsToSend: [.network]),
            instrumentations: [.anr: false, .lifeCycle: false],
            collectIPData: false,
            beforeSend: { $0 },
            enableSwizzling: false,
            proxyUrl: fakeProxy,
            traceParentInHeader: traceParent,
            mobileVitals: [.cpuDetector: false],
            networkExtraConfig: [NetworkCaptureRule(url: "api.example.invalid",
                                                    reqHeaders: ["Authorization", "X-Request-Id"],
                                                    resHeaders: ["Set-Cookie"],
                                                    collectReqPayload: true,
                                                    collectResPayload: false)],
            shouldInstrumentNetworkRequest: { _ in true },
            tracesExporter: { _ in },
            shouldSendText: { _, _ in true },
            resolveTargetName: { _ in nil },
            urlMasking: UrlMaskingOptions(params: ["tenant_id"], mode: .maskAll),
            debug: true)
    }
}
