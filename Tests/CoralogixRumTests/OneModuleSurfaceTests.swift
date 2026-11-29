//
//  OneModuleSurfaceTests.swift
//  Coralogix-Rum-Tests
//
//  The SDK ships as ONE module, `Coralogix`. The types a customer (or a hybrid plugin) reaches with
//  a plain `import Coralogix` must be declared in that module, keep their names, and stay public.
//  Everything else is internal (3.0.0); `RemovedPublicSurfaceTests` pins that side.
//
//  This file imports the module WITHOUT `@testable`, so it stops compiling if any type or member
//  named below loses `public`, is renamed, or changes signature.
//
//  Header contract — symbols the implementation may create for this file: NONE. Every name used
//  here exists today; the move only changes the module they are declared in.
//
//  - `testCustomerTypes_areDeclaredInModuleCoralogix` — fails until the types move into `Coralogix`.
//  - `testCustomerTypes_compileThroughAPlainImport` — compiles and passes today; must keep doing so.
//

import XCTest
import UIKit
import Coralogix

final class OneModuleSurfaceTests: XCTestCase {

    // MARK: - Declared in module `Coralogix`

    func testCustomerTypes_areDeclaredInModuleCoralogix() {
        let reflected: [String] = [
            String(reflecting: CoralogixDomain.self),
            String(reflecting: CoralogixLogSeverity.self),
            String(reflecting: ExcludableInstrumentation.self),
            String(reflecting: Keys.self),
            String(reflecting: Log.self),
        ]
        XCTAssertEqual(reflected, [
            "Coralogix.CoralogixDomain",
            "Coralogix.CoralogixLogSeverity",
            "Coralogix.ExcludableInstrumentation",
            "Coralogix.Keys",
            "Coralogix.Log",
        ])
    }

    // MARK: - Plain-import compile guard

    func testCustomerTypes_compileThroughAPlainImport() {
        // Every region a customer can pass to `CoralogixExporterOptions(coralogixDomain:)`.
        let domains: [CoralogixDomain] = [.EU1, .EU2, .US1, .US2, .US3, .AP1, .AP2, .AP3, .STG]
        XCTAssertEqual(domains.count, 9)
        XCTAssertEqual(CoralogixDomain(rawValue: CoralogixDomain.US2.rawValue), .US2)

        // `CoralogixRum.log(severity:message:...)` argument.
        let severities: [CoralogixLogSeverity] = [.debug, .verbose, .info, .warn, .error, .critical]
        XCTAssertEqual(severities.count, 6)

        // `CoralogixExporterOptions(excludeFromSampling:)` element; bridges build it from raw strings.
        XCTAssertEqual(ExcludableInstrumentation.allCases.count, 9)
        XCTAssertEqual(ExcludableInstrumentation(rawValue: "errors"), .errors)

        // Wire keys the hybrid plugins read by name.
        let pluginKeys: [Keys] = [
            .accountId, .accountName, .anr, .application, .applicationName, .arch, .buildId,
            .collectIPData, .data, .debug, .enableSwizzling, .environment, .errorMessage, .errorType,
            .event, .excludeFromSampling, .ignoreErrors, .ignoreUrls, .instrumentations,
            .isCrash, .keyStackTrace, .labels, .message, .mobileVitals, .name,
            .obfuscated, .parentSpanId, .proxyUrl, .sessionId, .severity, .spanId,
            .stackTraceType, .swift, .traceParentInHeader, .url, .userContext, .userEmail, .userId,
            .userMetadata, .userName, .value, .version, .virt,
            .source, .traceparentSampled, .traceparentSessionId,
        ]
        XCTAssertEqual(pluginKeys.count, 46)

        // Logging façade the Flutter plugin calls.
        Log.d("plain-import guard")
        Log.w("plain-import guard")
        Log.e("plain-import guard")

        // Deliberate masking the React Native plugin sets and reads on native views.
        let view = UIView()
        view.cxMask = true
        XCTAssertTrue(view.cxMask)
        XCTAssertTrue(view.isInsideMaskedSubtree)
        let deliberate: ([UIWindow]?) -> [CGRect]? = UIView.deliberateMaskRects(in:)
        XCTAssertEqual(deliberate([]), [])
    }
}
