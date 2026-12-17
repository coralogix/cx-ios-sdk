//
//  RemovedPublicSurfaceTests.swift
//  Coralogix-Rum-Tests
//
//  3.0.0 removes public API that only the old session replay used. Swift cannot compile a check
//  that a symbol is absent, so these tests read the SDK's own sources:
//  - the nine session getters the replay facade added to `CoralogixRum` (`getSessionId`, the
//    documented property, stays; `KeptPublicGettersTests` pins it);
//  - `SessionManager.sessionChangedCallback`, whose only user was the old replay;
//  - the SDK internals the old `CoralogixInternal` module made public, which no consumer needs
//    (`OneModuleSurfaceTests` pins the ones that stay public).
//

import XCTest

final class RemovedPublicSurfaceTests: XCTestCase {

    private static let removedGetters = [
        "isDebug", "getSessionCreationTimestamp", "getApplication", "getCoralogixDomain", "getProxyUrl",
        "getPublicKey", "getSessionID", "isIdle", "isSessionSampledIn",
    ]

    func testReplayFacadeSessionGetters_areNotPublic() throws {
        let sources = try Self.sdkSources()
        XCTAssertFalse(sources.isEmpty, "fixture: the SDK sources were found")

        for name in Self.removedGetters {
            let pattern = try NSRegularExpression(pattern: #"public\s+func\s+\#(name)\s*\("#)
            let hits = sources.filter { _, text in
                pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            }.map(\.key)
            XCTAssertEqual(hits, [], "`\(name)()` must not be public API any more")
        }
    }

    func testSessionChangedCallback_isDeleted() throws {
        let sources = try Self.sdkSources()
        XCTAssertFalse(sources.isEmpty, "fixture: the SDK sources were found")

        let hits = sources.filter { $0.value.contains("sessionChangedCallback") }.map(\.key)
        XCTAssertEqual(hits, [], "the session-changed callback is deleted")
    }

    /// Declarations that must not carry `public` any more, by the source text that declares them.
    private static let internalDeclarations = [
        "enum Global", "struct SDKSampler", "enum WireValues", "enum CoralogixEventType", "var eventType",
        "protocol CXLogger", "extension CXLogger", "struct NoopLogger", "final class OSLogger", "enum LogLevel",
        "enum HTTPMethod", "enum URLScheme", "enum InteractionEventName", "enum ScrollDirection",
        "extension String", "extension Double", "extension TimeInterval", "extension UIWindow", "extension UIView",
        "static var isDebug", "static var shared", "func initializeLifeCycleInstrumentation",
        "func initializeUserActionsInstrumentation", "func initializeNetworkInstrumentation",
        "func initializeCrashInstrumentation", "func initializeMobileVitalsInstrumentation",
        "func initializeANRInstrumentation", "func initializeNavigationInstrumentation",
        "var hasRecording", "func doesSessionHasRecording",
    ]

    func testSdkInternals_areNotPublic() throws {
        let sources = try Self.sdkSources().filter { !$0.key.contains("/Otel/") } // the vendored OTel keeps its own API
        XCTAssertFalse(sources.isEmpty, "fixture: the SDK sources were found")
        XCTAssertTrue(sources.values.contains { $0.contains("enum Global") }, "fixture: the declarations are scanned")

        for declaration in Self.internalDeclarations {
            let hits = sources.filter { $0.value.contains("public \(declaration)") }.map(\.key)
            XCTAssertEqual(hits, [], "`\(declaration)` must not be public API any more")
        }
    }

    // MARK: - Helpers

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CoralogixRumTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    /// Every Swift file under `Coralogix/Sources`, by path relative to the repo root.
    private static func sdkSources() throws -> [String: String] {
        let root = repoRoot.appendingPathComponent("Coralogix/Sources")
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [:] }
        var sources: [String: String] = [:]
        for case let url as URL in walker where url.pathExtension == "swift" {
            sources[url.path.replacingOccurrences(of: repoRoot.path + "/", with: "")] =
                try String(contentsOf: url, encoding: .utf8)
        }
        return sources
    }
}
