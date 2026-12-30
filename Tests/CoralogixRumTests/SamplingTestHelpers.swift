//
//  SamplingTestHelpers.swift
//
//  Shared helpers for the sampling-decoupling test surface (PIPEV2-3365). Used by
//  `LogSamplingDecouplingTests` (T4 — native path via `tracesExporter`) and
//  `HybridAPITests` T5 cases (hybrid path via `beforeSendCallBack`). Both paths
//  converge on the same per-span filter in `CoralogixExporter.export()`, so they
//  collect into the same `EventTypeCapture` shape.
//

import Foundation
import XCTest
@testable import Coralogix

/// Thread-safe append-only collector for `event_type` strings observed by either the
/// `tracesExporter` callback (raw OTLP shape) or the `beforeSendCallBack` (encoded CxSpan).
/// Both observation points sit below the per-span sampling filter in `CoralogixExporter.export()`,
/// so they yield the same set of strings — tests assert against `eventTypes` regardless of
/// which surface they wired.
final class EventTypeCapture {
    private let lock = NSLock()
    private var values: [String] = []

    /// Atomically appends a batch of event_type strings. Single lock acquisition per batch
    /// (not per element), so concurrent observers always see whole-batch boundaries — and
    /// the export hot path takes the lock at most once per `export()` call.
    func append(_ types: [String]) {
        guard !types.isEmpty else { return }
        lock.lock()
        values.append(contentsOf: types)
        lock.unlock()
    }

    var eventTypes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    /// Returns a closure suitable for `CoralogixExporterOptions.tracesExporter`. Walks the
    /// OTLP shape (resourceSpans → scopeSpans → spans) and pulls every `event_type` attribute.
    /// Captures `self` strongly so the test's local `let capture = …` only needs to outlive
    /// the test method (the rum/exporter retain the closure for the duration of export).
    func tracesExporterCallback() -> TracesExporterCallback {
        return { data in
            let types = data.tracesData.resourceSpans.flatMap { resourceSpan in
                resourceSpan.scopeSpans.flatMap { scopeSpan in
                    scopeSpan.spans.compactMap { span -> String? in
                        guard let kv = span.attributes.first(where: { $0.key == Keys.eventType.rawValue }) else {
                            return nil
                        }
                        if case .stringValue(let value) = kv.value { return value }
                        return nil
                    }
                }
            }
            self.append(types)
        }
    }

    /// Returns a closure suitable for `CoralogixExporterOptions.beforeSendCallBack`. Walks
    /// the encoded CxSpan dictionary (`text → cx_rum → event_context → type`) — the shape
    /// hybrid bridges (Flutter/RN) receive at the platform-channel boundary.
    func beforeSendCallback() -> ([[String: Any]]) -> Void {
        return { batch in
            self.append(batch.compactMap(Self.encodedEventType))
        }
    }

    private static func encodedEventType(in dict: [String: Any]) -> String? {
        guard let text = dict[Keys.text.rawValue] as? [String: Any],
              let cxRum = text[Keys.cxRum.rawValue] as? [String: Any],
              let eventContext = cxRum[Keys.eventContext.rawValue] as? [String: Any],
              let type = eventContext[Keys.type.rawValue] as? String else {
            return nil
        }
        return type
    }
}

/// Builds `CoralogixExporterOptions` for sampling tests. `beforeSendCallBack` is a `public var`
/// on the options (not an init parameter), so hybrid tests assign it post-init at the call site.
func makeSamplingOptions(sampleRate: Int,
                         exclude: Set<ExcludableInstrumentation>,
                         instrumentations: [CoralogixExporterOptions.InstrumentationType: Bool]? = nil,
                         traceParentInHeader: [String: Any]? = nil,
                         enableSwizzling: Bool = true,
                         ignoreUrls: [String] = [],
                         ignoreErrors: [String] = [],
                         tracesExporter: TracesExporterCallback? = nil) -> CoralogixExporterOptions {
    return CoralogixExporterOptions(
        coralogixDomain: .US2,
        userContext: nil,
        environment: "test",
        application: "TestApp",
        version: "1.0.0",
        publicKey: "test-key",
        ignoreUrls: ignoreUrls,
        ignoreErrors: ignoreErrors,
        labels: nil,
        sessionSampleRate: sampleRate,
        excludeFromSampling: exclude,
        instrumentations: instrumentations,
        enableSwizzling: enableSwizzling,
        traceParentInHeader: traceParentInHeader,
        tracesExporter: tracesExporter,
        debug: false
    )
}

/// What a hybrid wrapper hands back through `sendBeforeSendData` in place of a crash its
/// `beforeSend` dropped: the span id native handed the crash over with, and the mark.
func makeBeforeSendDroppedMark(spanId: String) -> [String: Any] {
    [Keys.beforeSendDropped.rawValue: true,
     Keys.text.rawValue: [Keys.cxRum.rawValue: [Keys.spanId.rawValue: spanId]]]
}

/// The mark a wrapper hands back for `event`, an encoded event native handed to its `beforeSend`.
func makeBeforeSendDroppedMark(for event: [String: Any]) throws -> [String: Any] {
    makeBeforeSendDroppedMark(spanId: try XCTUnwrap(CoralogixExporter.spanId(of: event)))
}

/// Every public instrumentation switch turned off. The truth-table rows that describe
/// "options set all to false" start from this and flip individual keys back on.
let allInstrumentationsOff: [CoralogixExporterOptions.InstrumentationType: Bool] = [
    .mobileVitals: false,
    .custom: false,
    .errors: false,
    .network: false,
    .userActions: false,
    .anr: false,
    .lifeCycle: false
]

/// `traceParentInHeader` with propagation switched on and no URL allowlist, i.e. inject on every
/// request. Mirrors the shape `TraceParentInHeader(params:)` parses.
let traceParentEnabled: [String: Any] = [Keys.enable.rawValue: true]

/// Builds a `SpanData` that survives the encoding pipeline (`CxRumBuilder.build()` requires
/// session attributes) and carries the `event_type` under test. No `httpUrl`, no
/// `errorMessage`, so the URL and error filters in `export()` are no-ops.
///
/// Carries the per-span `is_session_sampled_in` stamp SessionManager burns at creation, since
/// the export sampling filter reads that stamp (not the exporter's live flag). Defaults to
/// `sampledIn: true` — the sampled-in / filter-no-op case; sampled-out sessions pass `false`.
func makeSamplingSpan(eventType: CoralogixEventType,
                      sampledIn: Bool = true,
                      extraAttributes: [String: AttributeValue] = [:]) -> SpanData {
    let baseAttributes: [String: AttributeValue] = [
        Keys.eventType.rawValue: AttributeValue(eventType.rawValue),
        Keys.spanSessionSampledIn.rawValue: AttributeValue(sampledIn ? "true" : "false"),
        Keys.severity.rawValue: AttributeValue("3"),
        Keys.source.rawValue: AttributeValue("console"),
        Keys.environment.rawValue: AttributeValue("test"),
        Keys.userId.rawValue: AttributeValue("uid"),
        Keys.userName.rawValue: AttributeValue("Test User"),
        Keys.userEmail.rawValue: AttributeValue("test@example.com"),
        Keys.sessionId.rawValue: AttributeValue("session_001"),
        Keys.sessionCreationDate.rawValue: AttributeValue("1609459200")
    ]
    let attributes = baseAttributes.merging(extraAttributes) { _, extra in extra }
    return SpanData(traceId: TraceId.random(),
                    spanId: SpanId.random(),
                    name: "testSpan_\(eventType.rawValue)",
                    kind: .client,
                    startTime: Date(),
                    attributes: attributes,
                    endTime: Date(),
                    hasEnded: true)
}

/// Test-only `SpanUploading` that returns `.success` without network I/O. Shared by all
/// sampling-decoupling tests so we don't keep duplicating per-file mocks.
final class SamplingMockSpanUploader: SpanUploading {
    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        return .delivered
    }
}

/// Test-only `SpanUploading` that captures the encoded wire dicts so tests can assert on the
/// final `text.cx_rum.*` payload (the actual ingest shape), without network I/O.
final class CapturingSpanUploader: SpanUploading {
    private let lock = NSLock()
    private var uploaded: [[String: Any]] = []

    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        lock.lock(); defer { lock.unlock() }
        uploaded.append(contentsOf: spans)
        return .delivered
    }

    /// Every uploaded wire dict, in upload order.
    var uploadedSpans: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return uploaded
    }

    /// The `text.cx_rum` dict of every uploaded span, in upload order.
    func cxRumPayloads() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return uploaded.compactMap { span in
            (span[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any]
        }
    }

    func firstInternalContext() -> [String: Any]? {
        cxRumPayloads().lazy.compactMap { $0[Keys.internalContext.rawValue] as? [String: Any] }.first
    }
}
