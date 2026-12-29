//
//  CoralogixExporterTests.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 16/03/2025.
//

import XCTest
@testable import Coralogix

final class CoralogixExporterTests: XCTestCase {
    
    var coralogixExporter: CoralogixExporter!
    var options: CoralogixExporterOptions?
    var mockSpan: SpanDataProtocol!
    var statTime: Date!
    var endTime: Date!
    let labels = ["label1": "value1"]
    
    override func setUp() {
        super.setUp()
        statTime = Date()
        endTime = Date()
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [], //[".*\\.il$", "https://www.coralogix.com/academy"],
                                          ignoreErrors: [], //[".*errorcode=.*", "Im cusom Error"],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // RUM keeps itself alive until shutdown: start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
    }
    
    func test_shouldRemoveSpan_whenURLIsNil_returnsTrue() {
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        
        XCTAssertTrue(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }
    
    func test_shouldRemoveSpan_whenURLMatchesEndPoint_returnsFalse() {
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://ingress.us2.rum-ingress-coralogix.com/browser/v1beta/logs")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        
        XCTAssertFalse(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }
    
    func test_shouldRemoveSpan_whenURLDifferentAndIgnoreUrlsNil_returnsTrue() {
        //coralogixExporter.options.ignoreUrls = nil
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://coralogix.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        
        XCTAssertTrue(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }
    
    func test_shouldRemoveSpan_whenURLInIgnoreUrls_returnsFalse() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: ["https://ignore.com"],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://ignore.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        
        XCTAssertFalse(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }
    
    func test_shouldRemoveSpan_whenURLMatchesRegexInIgnoreUrls_returnsFalse() {        
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: ["ignore\\.com"],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://ignore.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        XCTAssertFalse(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }

    func test_shouldRemoveSpan_whenURLDoesNotMatchRegexInIgnoreUrls_returnsTrue() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: ["patternthatdoesnotmatch"],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://no-match.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        XCTAssertTrue(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }
    
    func test_shouldRemoveSpan_whenIgnoreUrlsEmpty_returnsTrue() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://any.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        XCTAssertTrue(coralogixExporter.shouldRemoveSpan(span: mockSpan))
    }
    
    func testShouldFilterIgnoreError_noErrorMessage_returnsTrue() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://any.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        let result = coralogixExporter.shouldFilterIgnoreError(span: mockSpan)
        XCTAssertTrue(result)
    }
    
    func testShouldFilterIgnoreError_messageInIgnoreList_returnsFalse() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: ["IgnoreThisError"],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.errorMessage.rawValue: AttributeValue("IgnoreThisError"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://any.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        let result = coralogixExporter.shouldFilterIgnoreError(span: mockSpan)
        XCTAssertFalse(result)
    }

    func testShouldFilterIgnoreError_messageMatchesRegex_returnsFalse() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: [#"\b\w*regex\w*\b"#],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.errorMessage.rawValue: AttributeValue("SomethingRegexErrorTriggered"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://any.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        let result = coralogixExporter.shouldFilterIgnoreError(span: mockSpan)
        XCTAssertFalse(result)
    }

    func testShouldFilterIgnoreError_messageNotMatched_returnsTrue() {
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        coralogixExporter = coralogixRum.coralogixExporter
        
        mockSpan = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                             Keys.eventType.rawValue: AttributeValue("log"),
                                             Keys.source.rawValue: AttributeValue("console"),
                                             Keys.environment.rawValue: AttributeValue("prod"),
                                             Keys.userId.rawValue: AttributeValue("12345"),
                                             Keys.userName.rawValue: AttributeValue("John Doe"),
                                             Keys.errorMessage.rawValue: AttributeValue("SomeOtherError"),
                                             Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                             Keys.sessionId.rawValue: AttributeValue("session_001"),
                                             Keys.sessionCreationDate.rawValue: AttributeValue(1609459200),
                                             SemanticAttributes.httpUrl.rawValue: AttributeValue("https://any.com")],
                                startTime: statTime, endTime: endTime, spanId: "span123",
                                traceId: "trace123", name: "testSpan", kind: 1,
                                statusCode: ["status": "ok"],
                                resources: ["a": AttributeValue("1"),
                                            "b": AttributeValue("2"),
                                            "c": AttributeValue("3")])
        let result = coralogixExporter.shouldFilterIgnoreError(span: mockSpan)
        XCTAssertTrue(result)
    }

    func test_resolvedUrlString_withProxyUrl() {
        let proxyUrl = "https://proxy.example.com"
        let endPoint = coralogixExporter.endPoint
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          proxyUrl: proxyUrl,
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        
        // When
        let uploader = coralogixRum.coralogixExporter?.spanUploader as? SpanUploader
        let result = uploader?.resolvedUrlString(endPoint: endPoint)

        // Then
        guard let result = result else {
            XCTFail("URL should not be nil")
            return
        }

        XCTAssertTrue(result.contains(proxyUrl))
        XCTAssertTrue(result.contains("cxforward="))
        XCTAssertTrue(result.contains(CoralogixDomain.US2.rawValue))
    }
    
    func test_resolvedUrlString_withoutProxyUrl() {
        let endPoint = coralogixExporter.endPoint
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: nil,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [],
                                          ignoreErrors: [],
                                          labels: ["item" : "banana", "itemPrice" : 1000],
                                          proxyUrl: nil,
                                          debug: true)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let coralogixRum = CoralogixRum(options: options!)
        // When
        let uploader = coralogixRum.coralogixExporter?.spanUploader as? SpanUploader
        let result = uploader?.resolvedUrlString(endPoint: endPoint)

        // Then
        XCTAssertEqual(result, coralogixRum.coralogixExporter?.endPoint)
    }

    // MARK: - beforeSendCallBack tests (CX-32889)

    /// Helper: creates a SpanData that survives the full export pipeline
    /// (filtering, encoding, CxSpan creation).
    private func makeValidSpanData() -> SpanData {
        let attributes: [String: AttributeValue] = [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue("log"),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.userId.rawValue: AttributeValue("12345"),
            Keys.userName.rawValue: AttributeValue("John Doe"),
            Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200"),
            SemanticAttributes.httpUrl.rawValue: AttributeValue("https://example.com/api/data")
        ]
        let span = SpanData(traceId: TraceId.random(),
                            spanId: SpanId.random(),
                            name: "testSpan",
                            kind: .client,
                            startTime: Date(),
                            attributes: attributes,
                            endTime: Date(),
                            hasEnded: true)
        return span
    }

    func test_export_invokesBeforeSendCallBack_forFlutter() {
        // Flutter/ReactNative: when beforeSendCallBack is set, spans go to
        // the callback (platform channel) instead of the native uploader.
        let expectation = expectation(description: "beforeSendCallBack should be invoked")
        var receivedSpans: [[String: Any]]?
        var didFulfill = false

        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: ["item": "banana"],
                                            debug: true)
        opts.beforeSendCallBack = { spans in
            // The SDK's own init span follows through the batch processor about two seconds
            // later and reaches this closure again if another hybrid-mode test is still running
            // (the exporter reads the framework from a static). Fulfilling a one-shot
            // expectation twice is an XCTest API violation that aborts the whole bundle, so
            // record the first batch only.
            guard !didFulfill else { return }
            didFulfill = true
            receivedSpans = spans
            expectation.fulfill()
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts, sdkFramework: .flutter(version: "1.0.0"))
        guard let exporter = rum.coralogixExporter else {
            XCTFail("Exporter should not be nil")
            return
        }

        let span = makeValidSpanData()
        let result = exporter.export(spans: [span], explicitTimeout: nil)

        waitForExpectations(timeout: 5)
        XCTAssertEqual(result, .success, "Export should return .success when beforeSendCallBack handles spans")
        XCTAssertNotNil(receivedSpans, "Callback should receive spans")
        XCTAssertFalse(receivedSpans?.isEmpty ?? true, "Callback should receive non-empty spans array")
    }

    func test_export_uploadsDirectly_whenFlutterAndBeforeSendCallBackIsNil() {
        // Previously, Flutter/ReactNative exports without a beforeSendCallBack
        // would silently drop spans. Verify this no longer happens by injecting
        // a mock uploader that records invocation without making network calls.
        let opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: ["item": "banana"],
                                            debug: true)
        // beforeSendCallBack is nil (default)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts, sdkFramework: .flutter(version: "1.0.0"))
        guard let exporter = rum.coralogixExporter else {
            XCTFail("Exporter should not be nil")
            return
        }

        let mockUploader = MockSpanUploader()
        exporter.spanUploader = mockUploader

        let span = makeValidSpanData()
        let result = exporter.export(spans: [span], explicitTimeout: nil)

        XCTAssertTrue(mockUploader.uploadCalled, "spanUploader.upload must be invoked when beforeSendCallBack is nil")
        XCTAssertFalse(mockUploader.uploadedSpans.isEmpty, "Upload should receive non-empty spans")
        XCTAssertEqual(result, .success, "Export should return .success from mock uploader")
    }

    func test_export_nativeBypassesBeforeSendCallBack() {
        // Native (Swift) clients must always upload via spanUploader,
        // even when beforeSendCallBack is set, so the exporter contract is preserved.
        var callbackInvoked = false

        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: ["item": "banana"],
                                            debug: true)
        opts.beforeSendCallBack = { _ in
            callbackInvoked = true
        }
        // Default sdkFramework is .swift (native)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else {
            XCTFail("Exporter should not be nil")
            return
        }

        let span = makeValidSpanData()
        _ = exporter.export(spans: [span], explicitTimeout: nil)

        XCTAssertFalse(callbackInvoked, "Native clients must not route spans through beforeSendCallBack")
    }

    // MARK: - BUGV2-5379: beforeSend severity change must adjust errorCount

    // MARK: - Concurrent option updates

    // Writers run on the caller's thread (the React Native TurboModule queue in production)
    // while spans encode on the processing queue. Unsynchronized, this over-releases the labels
    // dictionary storage and the test process crashes within the first second.
    func test_concurrentOptionUpdates_whileEncodingSpans_doNotRace() {
        let opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            labels: [:],
                                            debug: false)
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }

        let iterations = 20000
        let encodeIterations = 500
        let span = makeErrorSpanData()
        let group = DispatchGroup()
        var encodedCount = 0

        // Dedicated threads so the loops genuinely overlap rather than queueing on one worker.
        // Copying the options is the racing read; encoding covers the real export path.
        func run(_ body: @escaping () -> Void) {
            group.enter()
            Thread { body(); group.leave() }.start()
        }
        run {
            for i in 0..<iterations {
                var labels: [String: Any] = ["key": "value-\(i)"]
                for k in 0..<16 { labels["k\(k)"] = "v\(i)-\(k)" }
                rum.set(labels: labels)
            }
            rum.setUserContext(userContext: UserContext(userId: "user-final",
                                                        userName: "name",
                                                        userEmail: "e@x.com",
                                                        userMetadata: [:]))
            rum.setApplicationContext(application: "app-final", version: "v-final")
        }
        run {
            for _ in 0..<iterations { _ = rum.options?.labels?.count }
        }
        run {
            for _ in 0..<encodeIterations {
                encodedCount += exporter.encodeSpans(spans: [span]).count
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(encodedCount, encodeIterations)
        let final = exporter.getOptions()
        XCTAssertEqual(final.labels?["key"] as? String, "value-\(iterations - 1)")
        XCTAssertEqual(final.userContext?.userId, "user-final")
        XCTAssertEqual(final.application, "app-final")
        XCTAssertEqual(final.version, "v-final")
    }

    private func makeErrorSpanData(sessionId: String = "session_001") -> SpanData {
        let attributes: [String: AttributeValue] = [
            Keys.severity.rawValue: AttributeValue("5"),
            Keys.eventType.rawValue: AttributeValue("error"),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.userId.rawValue: AttributeValue("12345"),
            Keys.userName.rawValue: AttributeValue("John Doe"),
            Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
            Keys.sessionId.rawValue: AttributeValue(sessionId),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200"),
            SemanticAttributes.httpUrl.rawValue: AttributeValue("https://example.com/api/data")
        ]
        return SpanData(traceId: TraceId.random(),
                        spanId: SpanId.random(),
                        name: "errorSpan",
                        kind: .client,
                        startTime: Date(),
                        attributes: attributes,
                        endTime: Date(),
                        hasEnded: true)
    }

    func test_beforeSend_errorDowngradedToInfo_decrementsErrorCount() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                eventContext[Keys.severity.rawValue] = CoralogixLogSeverity.info.rawValue
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertFalse(encoded.isEmpty, "Span should not be dropped")
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 0,
                       "errorCount should be 0 after beforeSend downgrades Error to Info")
    }

    func test_beforeSend_errorDowngraded_updatesSnapshotContextErrorCount() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                eventContext[Keys.severity.rawValue] = CoralogixLogSeverity.info.rawValue
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        guard let span = encoded.first,
              let textDict = span[Keys.text.rawValue] as? [String: Any],
              let cxRumDict = textDict[Keys.cxRum.rawValue] as? [String: Any],
              let snapshotDict = cxRumDict[Keys.snapshotContext.rawValue] as? [String: Any],
              let errorCount = snapshotDict[Keys.errorCount.rawValue] as? Int else {
            return XCTFail("snapshotContext not found in encoded span")
        }
        XCTAssertEqual(errorCount, 0,
                       "snapshotContext.errorCount should reflect the decremented count")
    }

    func test_beforeSend_errorSpanDropped_decrementsErrorCount() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { _ in return nil }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertTrue(encoded.isEmpty, "Dropped span should produce empty result")
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 0,
                       "errorCount should be 0 after error span is dropped by beforeSend")
    }

    /// Covers the case where the original span had no snapshotContext (non-error, non-navigation,
    /// < 1 minute since last snapshot) and beforeSend upgrades severity to Error.
    /// updateSnapshotErrorCount must create snapshotContext rather than bailing out.
    func test_beforeSend_nonErrorUpgradedToError_writesSnapshotContextWhenAbsent() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                eventContext[Keys.severity.rawValue] = CoralogixLogSeverity.error.rawValue
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        // Seed lastSnapshotEventTime so the 1-minute condition is false — ensures no snapshot
        // is produced during build, giving us a span without snapshotContext in originalCxRum.
        exporter.getSessionManager().lastSnapshotEventTime = Date()

        let encoded = exporter.encodeSpans(spans: [makeValidSpanData()])

        guard let span = encoded.first,
              let textDict = span[Keys.text.rawValue] as? [String: Any],
              let cxRumDict = textDict[Keys.cxRum.rawValue] as? [String: Any],
              let snapshotDict = cxRumDict[Keys.snapshotContext.rawValue] as? [String: Any],
              let errorCount = snapshotDict[Keys.errorCount.rawValue] as? Int else {
            return XCTFail("snapshotContext.errorCount should be written even when originalCxRum had no snapshotContext")
        }
        XCTAssertEqual(errorCount, 1,
                       "snapshotContext.errorCount must reflect the incremented count when beforeSend upgrades to Error")
    }

    func test_beforeSend_nonErrorUpgradedToError_incrementsErrorCount() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                eventContext[Keys.severity.rawValue] = CoralogixLogSeverity.error.rawValue
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeValidSpanData()])

        XCTAssertFalse(encoded.isEmpty, "Span should not be dropped")
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 1,
                       "errorCount should be 1 after beforeSend upgrades non-Error to Error")
    }

    // MARK: - snapshotContext tamper protection

    /// beforeSend injects a snapshotContext with a fabricated errorCount.
    /// The emitted span must contain the SDK-built value, not the injected one.
    func test_beforeSend_cannotOverrideSnapshotContext_fabricatedInjection() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var tampered = cxRum
            tampered[Keys.snapshotContext.rawValue] = [Keys.errorCount.rawValue: 999]
            return tampered
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        let errorCount = (encoded.first?[Keys.text.rawValue] as? [String: Any])
            .flatMap { $0[Keys.cxRum.rawValue] as? [String: Any] }
            .flatMap { $0[Keys.snapshotContext.rawValue] as? [String: Any] }
            .flatMap { $0[Keys.errorCount.rawValue] as? Int }
        XCTAssertNotEqual(errorCount, 999,
                          "beforeSend must not be able to overwrite snapshotContext.errorCount")
        XCTAssertEqual(errorCount, 1,
                       "snapshotContext.errorCount must reflect the SDK-built value")
    }

    /// beforeSend receives a subset that already has a 'snapshotContext' key re-added
    /// and mutates a nested field. The SDK-built snapshot must survive unchanged.
    func test_beforeSend_cannotMutateSnapshotContextFields() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var tampered = cxRum
            // Attempt partial mutation: inject a snapshotContext dict that only sets errorCount
            tampered[Keys.snapshotContext.rawValue] = [
                Keys.errorCount.rawValue: 0,
                Keys.viewCount.rawValue: 0
            ]
            return tampered
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        let snapshotDict = (encoded.first?[Keys.text.rawValue] as? [String: Any])
            .flatMap { $0[Keys.cxRum.rawValue] as? [String: Any] }
            .flatMap { $0[Keys.snapshotContext.rawValue] as? [String: Any] }
        let errorCount = snapshotDict.flatMap { $0[Keys.errorCount.rawValue] as? Int }
        XCTAssertEqual(errorCount, 1,
                       "Partial snapshotContext injection must not corrupt errorCount")
    }

    // MARK: - Severity normalisation (String / missing)

    /// beforeSend returns severity as a numeric String instead of Int.
    /// The cast `as? Int` would fail, so the old code silently skipped the decrement.
    func test_beforeSend_severityAsString_isNormalisedAndCountAdjusted() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                // Supply severity as String "3" rather than Int 3
                eventContext[Keys.severity.rawValue] = "\(CoralogixLogSeverity.info.rawValue)"
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertFalse(encoded.isEmpty, "Span should not be dropped")

        // Top-level severity must be the normalised Int
        XCTAssertEqual(encoded.first?[Keys.severity.rawValue] as? Int,
                       CoralogixLogSeverity.info.rawValue,
                       "Top-level severity should be normalised to Int")

        // text.cxRum.eventContext.severity must also be the normalised Int (not the raw String)
        let nestedSeverity = (encoded.first?[Keys.text.rawValue] as? [String: Any])
            .flatMap { $0[Keys.cxRum.rawValue] as? [String: Any] }
            .flatMap { $0[Keys.eventContext.rawValue] as? [String: Any] }
            .flatMap { $0[Keys.severity.rawValue] as? Int }
        XCTAssertEqual(nestedSeverity, CoralogixLogSeverity.info.rawValue,
                       "text.cxRum.eventContext.severity should match the normalised Int, not the raw String")

        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 0,
                       "errorCount should be decremented when severity String is normalised")
    }

    /// beforeSend returns an eventContext without a severity key.
    /// The fallback keeps the original severity, so no error-count adjustment should fire.
    func test_beforeSend_severityKeyAbsent_fallsBackToOriginalAndNoCountChange() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                eventContext.removeValue(forKey: Keys.severity.rawValue)
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertFalse(encoded.isEmpty, "Span should not be dropped")
        // Original was Error(5), no change → errorCount stays at 1
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 1,
                       "errorCount should be unchanged when severity key is absent in beforeSend result")
        // Top-level severity should reflect the fallback (original) value
        XCTAssertEqual(encoded.first?[Keys.severity.rawValue] as? Int,
                       CoralogixLogSeverity.error.rawValue,
                       "Severity should fall back to the original value when key is absent")
    }

    /// beforeSend removes eventContext entirely and expresses the severity change via a
    /// top-level "severity" key. The counter and snapshotContext must still be adjusted.
    func test_beforeSend_removesEventContext_topLevelSeverityUsed_counterAdjusted() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        // Downgrade error → info by removing eventContext and setting top-level severity
        opts.beforeSend = { cxRum in
            var modified = cxRum
            modified.removeValue(forKey: Keys.eventContext.rawValue)
            modified[Keys.severity.rawValue] = CoralogixLogSeverity.info.rawValue
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertFalse(encoded.isEmpty, "Span should not be dropped")
        // Error was decremented because severity crossed the Error boundary downward
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 0,
                       "errorCount should be decremented when top-level severity downgrades from Error")
        // Top-level severity reflects the new value
        XCTAssertEqual(encoded.first?[Keys.severity.rawValue] as? Int,
                       CoralogixLogSeverity.info.rawValue,
                       "Top-level severity should reflect the top-level override from beforeSend")
    }

    /// beforeSend removes eventContext entirely with no severity key at all.
    /// The fallback keeps the original severity and no counter adjustment fires.
    func test_beforeSend_removesEventContextNoSeverity_fallsBackToOriginalNoCountChange() {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = { cxRum in
            var modified = cxRum
            modified.removeValue(forKey: Keys.eventContext.rawValue)
            // No severity key — fallback path should preserve original severity
            return modified
        }
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertFalse(encoded.isEmpty, "Span should not be dropped")
        // Original was Error(5); no change → counter stays at 1
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 1,
                       "errorCount must be unchanged when eventContext and severity are both absent")
    }

    // MARK: - beforeSend compensation for an error of a session that is no longer live
    //
    // A recovered crash is counted on its own session's persisted record, never on the live
    // counter, so the beforeSend compensation has to undo it on that record too.

    private let crashedSessionRecord = SessionSnapshotRecord(sessionId: "crashed-session",
                                                             errorCount: 2,
                                                             viewCount: 3,
                                                             actionCount: 4,
                                                             hasRecording: false)

    /// A launch whose previous launch persisted `crashedSessionRecord`, with one error of its own.
    private func makeRumRecoveringCrashedSession(snapshots: URL = SessionSnapshotStore.temporaryDirectory(),
                                                 beforeSend: @escaping ([String: Any]) -> [String: Any]?) -> CoralogixRum {
        var opts = CoralogixExporterOptions(coralogixDomain: .US2,
                                            userContext: nil,
                                            environment: "PROD",
                                            application: "TestApp-iOS",
                                            version: "1.0",
                                            publicKey: "token",
                                            ignoreUrls: [],
                                            ignoreErrors: [],
                                            labels: [:],
                                            debug: true)
        opts.beforeSend = beforeSend
        let sessionManager = SessionManager(snapshotStore: .relaunched(after: crashedSessionRecord, directory: snapshots))
        sessionManager.incrementErrorCounter()
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        return CoralogixRum(options: opts, sessionManager: sessionManager)
    }

    func test_beforeSend_dropsLiveError_uncountsItFromThePersistedRecordToo() {
        let snapshots = SessionSnapshotStore.temporaryDirectory()
        let rum = makeRumRecoveringCrashedSession(snapshots: snapshots, beforeSend: { _ in nil })
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        exporter.getSessionManager().makeLive()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData()])

        XCTAssertTrue(encoded.isEmpty, "Precondition: beforeSend dropped the error")
        XCTAssertEqual(SessionSnapshotStore.temporary(directory: snapshots, launchId: "next-launch").record(for: "session_001")?.errorCount, 1,
                       "A crash before the next snapshot must recover the session's own error, not the dropped one")
    }

    func test_beforeSend_dropsErrorOfAnotherSession_uncountsItFromThatSessionOnly() {
        let rum = makeRumRecoveringCrashedSession(beforeSend: { _ in nil })
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }
        let sessionManager = exporter.getSessionManager()

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData(sessionId: "crashed-session")])

        XCTAssertTrue(encoded.isEmpty, "Precondition: beforeSend dropped the error")
        XCTAssertEqual(sessionManager.getErrorCount(), 1,
                       "Dropping another session's error must not uncount the live session's own error")
        XCTAssertEqual(sessionManager.snapshotStore.record(for: "crashed-session")?.errorCount, 2,
                       "The dropped error is uncounted from the session it was counted on")
    }

    func test_beforeSend_downgradesErrorOfAnotherSession_snapshotKeepsThatSessionsCount() throws {
        let rum = makeRumRecoveringCrashedSession(beforeSend: { cxRum in
            var modified = cxRum
            if var eventContext = modified[Keys.eventContext.rawValue] as? [String: Any] {
                eventContext[Keys.severity.rawValue] = CoralogixLogSeverity.info.rawValue
                modified[Keys.eventContext.rawValue] = eventContext
            }
            return modified
        })
        guard let exporter = rum.coralogixExporter else { return XCTFail("Exporter nil") }

        let encoded = exporter.encodeSpans(spans: [makeErrorSpanData(sessionId: "crashed-session")])

        let cxRumDict = try XCTUnwrap((encoded.first?[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any])
        let snapshot = try XCTUnwrap(cxRumDict[Keys.snapshotContext.rawValue] as? [String: Any])
        XCTAssertEqual(snapshot[Keys.errorCount.rawValue] as? Int, 2,
                       "A downgraded error leaves its session's persisted count as it was")
        XCTAssertEqual(snapshot[Keys.viewCount.rawValue] as? Int, 3)
        XCTAssertEqual(exporter.getSessionManager().getErrorCount(), 1)
    }

    // MARK: - tracesExporter tests (CX-35959)

    func test_tracesExporter_callbackInvokedWithOtlpData() {
        let expectation = expectation(description: "tracesExporter callback should be invoked")
        var receivedData: CoralogixTraceExporterData?
        var didFulfill = false

        let opts = CoralogixExporterOptions(
            coralogixDomain: .US2,
            userContext: nil,
            environment: "PROD",
            application: "TestApp-iOS",
            version: "1.0",
            publicKey: "token",
            ignoreUrls: [],
            ignoreErrors: [],
            labels: [:],
            tracesExporter: { data in
                receivedData = data
                // Export may run more than once (e.g. batch processor + explicit export); assert first callback only.
                if !didFulfill {
                    didFulfill = true
                    expectation.fulfill()
                }
            },
            debug: true
        )
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else {
            return XCTFail("Exporter should not be nil")
        }

        let mockUploader = MockSpanUploader()
        exporter.spanUploader = mockUploader

        let span = makeValidSpanData()
        _ = exporter.export(spans: [span], explicitTimeout: nil)

        waitForExpectations(timeout: 5)
        XCTAssertNotNil(receivedData, "Callback should receive CoralogixTraceExporterData")
        XCTAssertGreaterThan(receivedData?.spanCount ?? 0, 0, "Should have at least one span")
        XCTAssertNotNil(receivedData?.jsonData, "JSON data should be available")
    }

    func test_tracesExporter_set_preservesInstrumentationDataInCxLogs() {
        // tracesExporter is additive — it receives raw OTLP data but must NOT suppress
        // instrumentation_data from the CX log pipeline. The RUM trace view requires
        // instrumentation_data.otelSpan to reconstruct parent→child span hierarchies.
        let opts = CoralogixExporterOptions(
            coralogixDomain: .US2,
            userContext: nil,
            environment: "PROD",
            application: "TestApp-iOS",
            version: "1.0",
            publicKey: "token",
            ignoreUrls: [],
            ignoreErrors: [],
            labels: [:],
            tracesExporter: { _ in },
            debug: true
        )
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else {
            return XCTFail("Exporter should not be nil")
        }

        let mockUploader = MockSpanUploader()
        exporter.spanUploader = mockUploader

        let attributes: [String: AttributeValue] = [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue("network-request"),
            Keys.source.rawValue: AttributeValue("fetch"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.userId.rawValue: AttributeValue("12345"),
            Keys.userName.rawValue: AttributeValue("John Doe"),
            Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200"),
            SemanticAttributes.httpUrl.rawValue: AttributeValue("https://example.com/api/data")
        ]
        let span = SpanData(
            traceId: TraceId.random(),
            spanId: SpanId.random(),
            name: "networkSpan",
            kind: .client,
            startTime: Date(),
            attributes: attributes,
            endTime: Date(),
            hasEnded: true
        )
        _ = exporter.export(spans: [span], explicitTimeout: nil)

        XCTAssertTrue(mockUploader.uploadCalled, "Upload should be called")
        let hasInstrumentationData = mockUploader.uploadedSpans.contains { spanDict in
            spanDict[Keys.instrumentationData.rawValue] != nil
        }
        XCTAssertTrue(hasInstrumentationData,
                      "instrumentation_data must be preserved in CX logs even when tracesExporter is set")
    }

    func test_tracesExporter_notSet_preservesInstrumentationData() {
        let opts = CoralogixExporterOptions(
            coralogixDomain: .US2,
            userContext: nil,
            environment: "PROD",
            application: "TestApp-iOS",
            version: "1.0",
            publicKey: "token",
            ignoreUrls: [],
            ignoreErrors: [],
            labels: [:],
            tracesExporter: nil,  // Not set
            debug: true
        )
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else {
            return XCTFail("Exporter should not be nil")
        }

        let mockUploader = MockSpanUploader()
        exporter.spanUploader = mockUploader

        // Create a network-request span which normally includes instrumentation_data
        let attributes: [String: AttributeValue] = [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue("network-request"),
            Keys.source.rawValue: AttributeValue("fetch"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.userId.rawValue: AttributeValue("12345"),
            Keys.userName.rawValue: AttributeValue("John Doe"),
            Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200"),
            SemanticAttributes.httpUrl.rawValue: AttributeValue("https://example.com/api/data")
        ]
        let span = SpanData(
            traceId: TraceId.random(),
            spanId: SpanId.random(),
            name: "networkSpan",
            kind: .client,
            startTime: Date(),
            attributes: attributes,
            endTime: Date(),
            hasEnded: true
        )
        _ = exporter.export(spans: [span], explicitTimeout: nil)

        // Verify instrumentation_data is preserved
        XCTAssertTrue(mockUploader.uploadCalled, "Upload should be called")
        let hasInstrumentationData = mockUploader.uploadedSpans.contains { spanDict in
            spanDict[Keys.instrumentationData.rawValue] != nil
        }
        XCTAssertTrue(hasInstrumentationData,
                      "instrumentation_data should be preserved when tracesExporter is NOT set")
    }

    func test_tracesExporter_jsonDataContainsOtlpStructure() {
        var receivedJsonString: String?
        let expectation = expectation(description: "tracesExporter callback invoked")
        var didFulfill = false

        let opts = CoralogixExporterOptions(
            coralogixDomain: .US2,
            userContext: nil,
            environment: "PROD",
            application: "TestApp-iOS",
            version: "1.0",
            publicKey: "token",
            ignoreUrls: [],
            ignoreErrors: [],
            labels: [:],
            tracesExporter: { data in
                receivedJsonString = data.jsonString
                if !didFulfill {
                    didFulfill = true
                    expectation.fulfill()
                }
            },
            debug: true
        )
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else {
            return XCTFail("Exporter should not be nil")
        }

        let mockUploader = MockSpanUploader()
        exporter.spanUploader = mockUploader

        let span = makeValidSpanData()
        _ = exporter.export(spans: [span], explicitTimeout: nil)

        waitForExpectations(timeout: 5)

        XCTAssertNotNil(receivedJsonString, "JSON string should be available")
        XCTAssertTrue(receivedJsonString?.contains("resource_spans") ?? false,
                      "JSON should contain OTLP resource_spans structure")
        XCTAssertTrue(receivedJsonString?.contains("scope_spans") ?? false,
                      "JSON should contain OTLP scope_spans structure")
        XCTAssertTrue(receivedJsonString?.contains("trace_id") ?? false,
                      "JSON should contain trace_id field")
        XCTAssertTrue(receivedJsonString?.contains("span_id") ?? false,
                      "JSON should contain span_id field")
    }

    func test_tracesExporter_notCalled_whenNil() {
        // Verify that when tracesExporter is nil, export still works normally
        // (no callback to invoke, but upload should proceed)
        let opts = CoralogixExporterOptions(
            coralogixDomain: .US2,
            userContext: nil,
            environment: "PROD",
            application: "TestApp-iOS",
            version: "1.0",
            publicKey: "token",
            ignoreUrls: [],
            ignoreErrors: [],
            labels: [:],
            tracesExporter: nil,  // Explicitly nil
            debug: true
        )
        CoralogixRum.isInitialized = false // start a fresh SDK over the one left live
        let rum = CoralogixRum(options: opts)
        guard let exporter = rum.coralogixExporter else {
            return XCTFail("Exporter should not be nil")
        }

        let mockUploader = MockSpanUploader()
        exporter.spanUploader = mockUploader

        let span = makeValidSpanData()
        let result = exporter.export(spans: [span], explicitTimeout: nil)

        // Verify export succeeds and upload is called (normal behavior when tracesExporter is nil)
        XCTAssertEqual(result, .success, "Export should succeed")
        XCTAssertTrue(mockUploader.uploadCalled, "Regular upload should still happen when tracesExporter is nil")
    }

    override func tearDown() {
        #if DEBUG
        CoralogixExporter.testExportCallback = nil
        #endif
        super.tearDown()
    }
}

// MARK: - Test Doubles

private class MockSpanUploader: SpanUploading {
    var uploadCalled = false
    var uploadedSpans: [[String: Any]] = []

    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        uploadCalled = true
        uploadedSpans = spans
        return .delivered
    }
}
