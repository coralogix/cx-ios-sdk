//
//  CrashDeliveryTests.swift
//
//  Crash events (`error_context.is_crash`) must survive process death:
//  - hybrid path, with a wrapper `beforeSend` set: they are handed to it like every other
//    event, and upload only when it hands them back; a stored crash it drops is finished with
//  - the exporter confirms each crash upload per correlation id (`didConfirmCrashUpload(id:)`),
//    which gates purging the pending PLCrashReporter report on next launch
//  - `CoralogixRum.flush()` force-exports spans still queued in the batch
//    processor instead of waiting out the schedule delay
//

import XCTest
import CoralogixInternal
import Foundation

@testable import Coralogix

final class CrashDeliveryTests: XCTestCase {

    private var coralogixRum: CoralogixRum!

    // Each SDK these tests start runs the crash pass over the shared store: a crash an earlier
    // test or run left there would be handed over beside the one under test.
    override func setUpWithError() throws {
        try? FileManager.default.removeItem(at: CrashDeliveryStore.defaultFolder)
    }

    override func tearDownWithError() throws {
        coralogixRum?.shutdown()
        coralogixRum = nil
    }

    // MARK: - Fixtures

    /// Test-only `SpanUploading` with a configurable result that records every batch.
    private final class StubUploader: SpanUploading {
        var result: SpanExporterResultCode = .success
        private(set) var uploadedBatches: [[[String: Any]]] = []
        private(set) var uploadedKinds: [SpanUploadKind] = []
        private static let serverError = SpanUploadResult(disposition: .retryable, httpStatus: 500, retryAfter: nil, countsAsFailedUpload: true)
        func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
            uploadedBatches.append(spans)
            uploadedKinds.append(kind)
            return result == .success ? .delivered : Self.serverError
        }
        var uploadedEvents: [[String: Any]] { uploadedBatches.flatMap { $0 } }
    }

    /// An error-event `SpanData` that survives the encoding pipeline
    /// (`CxRumBuilder.build()` requires session attributes) and carries the
    /// `is_crash` flag under test. `crashEventId` nil is a crash with no stored copy: one reported
    /// live through the hybrid bridge.
    private func makeErrorSpan(isCrash: Bool, crashEventId: String? = "crash-id") -> SpanData {
        var attributes: [String: AttributeValue] = [
            Keys.eventType.rawValue: AttributeValue(CoralogixEventType.error.rawValue),
            Keys.severity.rawValue: AttributeValue("5"),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.environment.rawValue: AttributeValue("test"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200"),
            Keys.errorMessage.rawValue: AttributeValue("crash-delivery-test"),
            Keys.isCrash.rawValue: AttributeValue.bool(isCrash)
        ]
        if isCrash, let crashEventId {
            attributes[Keys.crashEventId.rawValue] = AttributeValue(crashEventId)
        }
        return SpanData(traceId: TraceId.random(),
                        spanId: SpanId.random(),
                        name: "errorSpan_isCrash_\(isCrash)",
                        kind: .client,
                        startTime: Date(),
                        attributes: attributes,
                        endTime: Date(),
                        hasEnded: true)
    }

    /// A recovered PLCrashReporter report, shaped the way recovery shapes one: an error event
    /// carrying a `threads` stack and a `crash_event_id`. `sessionSampledIn` mirrors the stamp
    /// `attribute(_:to:)` copies from the crash's record; `nil` leaves it unstamped, which the
    /// exporter treats as sampled in.
    private func makePendingReportSpan(crashEventId: String = "report-id",
                                       sessionSampledIn: Bool? = nil) -> SpanData {
        let threads = Helper.convertArrayOfStringToJsonString(array: [
            Helper.convertArrayToJsonString(array: [["frame_number": "0", "binary": "HostApp"]])
        ])
        var attributes: [String: AttributeValue] = [
            Keys.eventType.rawValue: AttributeValue(CoralogixEventType.error.rawValue),
            Keys.severity.rawValue: AttributeValue("5"),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.environment.rawValue: AttributeValue("test"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200"),
            Keys.isCrash.rawValue: AttributeValue.bool(true),
            Keys.exceptionType.rawValue: AttributeValue("SIGSEGV"),
            Keys.threads.rawValue: AttributeValue(threads),
            Keys.crashEventId.rawValue: AttributeValue(crashEventId)
        ]
        if let sessionSampledIn {
            attributes[Keys.spanSessionSampledIn.rawValue] = AttributeValue(String(sessionSampledIn))
        }
        return SpanData(traceId: TraceId.random(),
                        spanId: SpanId.random(),
                        name: "pendingCrashReportSpan",
                        kind: .client,
                        startTime: Date(),
                        attributes: attributes,
                        endTime: Date(),
                        hasEnded: true)
    }

    private func isCrashEvent(_ event: [String: Any]) -> Bool {
        let text = event[Keys.text.rawValue] as? [String: Any]
        let cxRum = text?[Keys.cxRum.rawValue] as? [String: Any]
        let errorContext = cxRum?[Keys.errorContext.rawValue] as? [String: Any]
        return errorContext?[Keys.isCrash.rawValue] as? Bool ?? false
    }

    private func makeHybridRum(beforeSend: @escaping ([[String: Any]]) -> Void,
                               tracesExporter: TracesExporterCallback? = nil) -> CoralogixRum {
        var opts = makeSamplingOptions(sampleRate: 100, exclude: [], tracesExporter: tracesExporter)
        opts.beforeSendCallBack = beforeSend
        return CoralogixRum(options: opts, sdkFramework: .reactNative(version: "2.0.0"))
    }

    /// A hybrid app whose wrapper set a `beforeSend`, with what native handed to it and the
    /// uploader its requests go to.
    private func startHybrid(tracesExporter: TracesExporterCallback? = nil) throws -> (CoralogixExporter, StubUploader, HandedToBeforeSend) {
        let handed = HandedToBeforeSend()
        coralogixRum = makeHybridRum(beforeSend: handed.append, tracesExporter: tracesExporter)
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader
        return (exporter, uploader, handed)
    }

    /// The one crash native handed to the wrapper's `beforeSend`. Other events of the SDK's own
    /// can reach the callback beside it.
    private func handedCrash(_ handed: HandedToBeforeSend) throws -> [String: Any] {
        let crashes = handed.events.filter(isCrashEvent)
        XCTAssertEqual(crashes.count, 1, "the crash is handed over once")
        return try XCTUnwrap(crashes.first)
    }

    /// The event native handed to the wrapper's `beforeSend` for `span`.
    private func handedEvent(of span: SpanData, in handed: HandedToBeforeSend) throws -> [String: Any] {
        try XCTUnwrap(handed.events.first { CoralogixExporter.spanId(of: $0) == span.spanId.hexString })
    }

    /// `event` carrying a label JSON cannot carry, as a Flutter `double.nan` arrives over the bridge.
    private func withUnserializableLabel(_ event: [String: Any]) throws -> [String: Any] {
        var text = try XCTUnwrap(event[Keys.text.rawValue] as? [String: Any])
        var cxRum = try XCTUnwrap(text[Keys.cxRum.rawValue] as? [String: Any])
        cxRum[Keys.labels.rawValue] = ["ratio": Double.nan]
        text[Keys.cxRum.rawValue] = cxRum
        var result = event
        result[Keys.text.rawValue] = text
        return result
    }

    private func remembersMode(of spanId: String, in exporter: CoralogixExporter) -> Bool {
        exporter.hybridModesLock.lock()
        defer { exporter.hybridModesLock.unlock() }
        return exporter.hybridModes.contains { $0.spanId == spanId }
    }

    // MARK: - Hybrid beforeSend

    func test_hybridExport_storedCrash_goesToBeforeSend_andUploadsOnlyWhenItComesBack() throws {
        let (exporter, uploader, handed) = try startHybrid()

        let result = exporter.export(
            spans: [makeErrorSpan(isCrash: true), makeSamplingSpan(eventType: .networkRequest)],
            explicitTimeout: nil
        )
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(result, .success)
        let crash = try handedCrash(handed)
        XCTAssertTrue(handed.events.contains { !isCrashEvent($0) }, "the event beside it goes to beforeSend as before")
        XCTAssertTrue(uploader.uploadedEvents.isEmpty, "nothing uploads before beforeSend hands it back")
        XCTAssertFalse(exporter.didConfirmCrashUpload(id: "crash-id"))

        exporter.sendBeforeSendData(data: [crash])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(uploader.uploadedEvents.count, 1)
        XCTAssertTrue(isCrashEvent(try XCTUnwrap(uploader.uploadedEvents.first)))
        XCTAssertEqual(uploader.uploadedKinds, [.storedCrash],
                       "a returned stored crash goes alone, with the stored-crash request settings")
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-id"),
                      "a delivered crash is confirmed, which is what deletes its file")

        // The correlation id must NOT reach the wire or the callback — it's an internal span
        // attribute used only for confirmation, not mapped into cx_rum.
        let leftNative = String(describing: uploader.uploadedEvents) + String(describing: handed.events)
        XCTAssertFalse(leftNative.contains("crash-id"),
                       "crash_event_id must not appear in what is handed over or uploaded")
        XCTAssertFalse(leftNative.contains(Keys.crashEventId.rawValue),
                       "crash_event_id key must not appear in what is handed over or uploaded")
    }

    /// The return call uploads live events synchronously; a stored crash's request can stay open
    /// for two minutes and must not hold the wrapper's thread.
    func test_hybridReturnedCrash_isUploadedOffTheCallersThread() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let release = DispatchSemaphore(value: 0)
        exporter.holdStoredCrashUploads(until: release)

        exporter.sendBeforeSendData(data: [try handedCrash(handed)])
        XCTAssertTrue(uploader.uploadedEvents.isEmpty, "the return call came back before the crash's request ran")

        release.signal()
        exporter.waitForStoredCrashUploads()
        XCTAssertEqual(uploader.uploadedEvents.count, 1)
    }

    func test_hybridExport_crashDroppedByBeforeSend_isFinishedWith_andNothingIsUploaded() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let crash = try handedCrash(handed)
        XCTAssertNil(exporter.crashUploadOutcome(id: "crash-id"), "precondition: nothing is settled at hand-over")

        exporter.sendBeforeSendData(data: [try makeBeforeSendDroppedMark(for: crash)])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(exporter.crashUploadOutcome(id: "crash-id"), .policyDropped,
                       "a crash the customer dropped is finished with, so its file is deleted")
        XCTAssertTrue(uploader.uploadedBatches.isEmpty, "a mark is never uploaded, and neither is its crash")
        XCTAssertFalse(exporter.isAwaitingHybridBeforeSend(crashId: "crash-id"), "the mark used the hand-over up")
    }

    /// A mark and the event it stands for in one call: the drop wins, whatever their order.
    func test_hybridExport_aMarkWinsOverItsEventInTheSameCall() throws {
        for markFirst in [true, false] {
            let (exporter, uploader, handed) = try startHybrid()
            _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
            let crash = try handedCrash(handed)
            let mark = try makeBeforeSendDroppedMark(for: crash)
            let spanId = try XCTUnwrap(CoralogixExporter.spanId(of: crash))
            XCTAssertTrue(remembersMode(of: spanId, in: exporter),
                          "precondition: the mode the crash was handed over with is kept — mark first: \(markFirst)")

            exporter.sendBeforeSendData(data: markFirst ? [mark, crash] : [crash, mark])
            exporter.waitForStoredCrashUploads()

            XCTAssertTrue(uploader.uploadedBatches.isEmpty, "mark first: \(markFirst)")
            XCTAssertEqual(exporter.crashUploadOutcome(id: "crash-id"), .policyDropped, "mark first: \(markFirst)")
            XCTAssertFalse(remembersMode(of: spanId, in: exporter),
                           "a mark releases the mode kept for its span id — mark first: \(markFirst)")
            coralogixRum.shutdown()
        }
    }

    /// A `beforeSend` can hand back a value JSON cannot carry. Serializing it would raise an
    /// Objective-C exception and crash the host on every launch that hands the crash over again.
    func test_hybridReturnedCrash_withAValueJSONCannotCarry_isRejectedWithoutRaising() throws {
        let (exporter, _, handed) = try startHybrid()
        exporter.spanUploader = SpanUploader(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)

        exporter.sendBeforeSendData(data: [try withUnserializableLabel(try handedCrash(handed))])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(exporter.crashUploadOutcome(id: "crash-id"), .rejected,
                       "refused for good, so its file is deleted and it is not handed over again")
    }

    /// One returned event JSON cannot carry is dropped alone; the rest of its batch still uploads.
    func test_hybridReturnedBatch_anEventJSONCannotCarry_isDropped_andTheRestUploads() throws {
        let (exporter, uploader, handed) = try startHybrid()
        let kept = makeErrorSpan(isCrash: false)
        let broken = makeErrorSpan(isCrash: false)
        _ = exporter.export(spans: [kept, broken], explicitTimeout: nil)

        exporter.sendBeforeSendData(data: [try handedEvent(of: kept, in: handed),
                                           try withUnserializableLabel(try handedEvent(of: broken, in: handed))])

        XCTAssertEqual(uploader.uploadedEvents.compactMap(CoralogixExporter.spanId), [kept.spanId.hexString])
    }

    /// Only the first event to come back for a hand-over is used.
    func test_hybridExport_aCrashHandedBackTwiceInOneCall_isUploadedOnce() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let crash = try handedCrash(handed)

        exporter.sendBeforeSendData(data: [crash, crash])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(uploader.uploadedEvents.count, 1)
    }

    /// A wrapper that hands an answered crash back again, in a later call, does not get it sent twice.
    func test_hybridExport_aCrashHandedBackAgainInALaterCall_isUploadedOnce() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let crash = try handedCrash(handed)

        exporter.sendBeforeSendData(data: [crash])
        exporter.waitForStoredCrashUploads()
        exporter.sendBeforeSendData(data: [crash])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(uploader.uploadedEvents.count, 1)
    }

    /// A `beforeSendDropped` key that is not a mark is taken off the event before it is sent.
    func test_hybridReturnedEvent_withAFalseDropMark_isSentWithoutTheKey() throws {
        let (exporter, uploader, handed) = try startHybrid()
        let kept = makeErrorSpan(isCrash: false)
        _ = exporter.export(spans: [kept], explicitTimeout: nil)
        var event = try handedEvent(of: kept, in: handed)
        event[Keys.beforeSendDropped.rawValue] = false

        exporter.sendBeforeSendData(data: [event])

        let uploaded = try XCTUnwrap(uploader.uploadedEvents.first)
        XCTAssertEqual(CoralogixExporter.spanId(of: uploaded), kept.spanId.hexString)
        XCTAssertEqual(Set(uploaded.keys), Set(event.keys).subtracting([Keys.beforeSendDropped.rawValue]))
    }

    /// A mark for `spanId` whose `beforeSendDropped` is the JSON literal `value`, decoded the way a
    /// JavaScript or Dart value arrives: `true` as a `CFBoolean`, `1` as an `NSNumber` that also
    /// reads as `true`.
    private func markFromBridge(_ value: String, spanId: String) throws -> [String: Any] {
        let json = """
            {"\(Keys.beforeSendDropped.rawValue)": \(value),
             "\(Keys.text.rawValue)": {"\(Keys.cxRum.rawValue)": {"\(Keys.spanId.rawValue)": "\(spanId)"}}}
            """
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try XCTUnwrap(object as? [String: Any])
    }

    func test_hybridExport_aMarkDecodedFromJSONTrue_dropsTheCrash() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let spanId = try XCTUnwrap(CoralogixExporter.spanId(of: try handedCrash(handed)))

        exporter.sendBeforeSendData(data: [try markFromBridge("true", spanId: spanId)])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(exporter.crashUploadOutcome(id: "crash-id"), .policyDropped)
        XCTAssertTrue(uploader.uploadedBatches.isEmpty)
    }

    /// A numeric 1 is not a mark, and without an event type the item is no event either: it is
    /// dropped, and the crash it names stays out as if it never came back.
    func test_hybridExport_aMarkOfNumericOne_isNotAMark_andTheCrashStaysOut() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let crash = try handedCrash(handed)
        let spanId = try XCTUnwrap(CoralogixExporter.spanId(of: crash))

        exporter.sendBeforeSendData(data: [try markFromBridge("1", spanId: spanId)])
        exporter.waitForStoredCrashUploads()

        XCTAssertNil(exporter.crashUploadOutcome(id: "crash-id"), "a numeric 1 does not drop the crash")
        XCTAssertTrue(uploader.uploadedBatches.isEmpty, "and the item is not sent in its place")
        XCTAssertTrue(exporter.isAwaitingHybridBeforeSend(crashId: "crash-id"))

        exporter.sendBeforeSendData(data: [crash])
        exporter.waitForStoredCrashUploads()
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-id"), "the crash is sent when it does come back")
    }

    func test_hybridExport_aSkeletonWithoutATypeForAStoredCrash_isNotSent() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        var skeleton = makeBeforeSendDroppedMark(spanId: try XCTUnwrap(CoralogixExporter.spanId(of: try handedCrash(handed))))
        skeleton[Keys.beforeSendDropped.rawValue] = "true"

        exporter.sendBeforeSendData(data: [skeleton])
        exporter.waitForStoredCrashUploads()

        XCTAssertTrue(uploader.uploadedBatches.isEmpty)
        XCTAssertNil(exporter.crashUploadOutcome(id: "crash-id"))
        XCTAssertTrue(exporter.isAwaitingHybridBeforeSend(crashId: "crash-id"))
    }

    /// An event the customer's beforeSend kept without a type is still sent, as on the native
    /// path; only an item carrying a malformed mark is left out.
    func test_hybridReturnedEvent_withoutAType_isUploaded_butNotWithAMalformedMark() throws {
        let (exporter, uploader, handed) = try startHybrid()
        let kept = makeErrorSpan(isCrash: false)
        _ = exporter.export(spans: [kept], explicitTimeout: nil)
        let event = try handedEvent(of: kept, in: handed)
        var withoutType = event
        var text = try XCTUnwrap(withoutType[Keys.text.rawValue] as? [String: Any])
        var cxRum = try XCTUnwrap(text[Keys.cxRum.rawValue] as? [String: Any])
        cxRum[Keys.eventContext.rawValue] = nil
        text[Keys.cxRum.rawValue] = cxRum
        withoutType[Keys.text.rawValue] = text
        var malformed = withoutType
        malformed[Keys.beforeSendDropped.rawValue] = "true"

        exporter.sendBeforeSendData(data: [malformed])
        XCTAssertTrue(uploader.uploadedBatches.isEmpty)

        exporter.sendBeforeSendData(data: [withoutType])
        XCTAssertEqual(uploader.uploadedEvents.compactMap(CoralogixExporter.spanId), [kept.spanId.hexString])
    }

    /// `tracesExporter` sees a stored crash when native has it, before the hand-over; neither
    /// its return nor a second hand-over of the same crash forwards it again.
    func test_hybridExport_storedCrash_reachesTracesExporterOnce() throws {
        let forwarded = ForwardedSpanNames()
        let (exporter, uploader, handed) = try startHybrid(tracesExporter: forwarded.append)
        let crashName = makeErrorSpan(isCrash: true).name

        for attempt in 1...2 {
            _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
            let crash = try XCTUnwrap(handed.events.filter(isCrashEvent).last, "attempt \(attempt)")
            exporter.sendBeforeSendData(data: [crash])
            exporter.waitForStoredCrashUploads()
        }

        XCTAssertEqual(uploader.uploadedEvents.count, 2, "the crash is sent both times")
        XCTAssertEqual(forwarded.names.filter { $0 == crashName }.count, 1, "but forwarded once")
    }

    /// A mark whose span id native never handed a stored crash over with settles nothing, and
    /// leaves the hand-overs still out as they were.
    func test_hybridExport_aMarkWithAnUnknownSpanId_deletesNothing() throws {
        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)

        exporter.sendBeforeSendData(data: [makeBeforeSendDroppedMark(spanId: SpanId.random().hexString)])
        exporter.waitForStoredCrashUploads()

        XCTAssertNil(exporter.crashUploadOutcome(id: "crash-id"), "no stored crash is settled")
        XCTAssertTrue(uploader.uploadedBatches.isEmpty)
        XCTAssertTrue(exporter.isAwaitingHybridBeforeSend(crashId: "crash-id"))

        exporter.sendBeforeSendData(data: [try handedCrash(handed)])
        exporter.waitForStoredCrashUploads()
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-id"), "the crash still out is sent when it comes back")
    }

    /// A crash reported live through the bridge has no file on disk: it takes the round trip like
    /// any live event, and uploads with the live batch when it comes back.
    func test_hybridExport_liveCrashWithoutAStoredCopy_goesToBeforeSend_andUploadsWhenItComesBack() throws {
        let (exporter, uploader, handed) = try startHybrid()

        let result = exporter.export(spans: [makeErrorSpan(isCrash: true, crashEventId: nil)], explicitTimeout: nil)

        XCTAssertEqual(result, .success)
        XCTAssertTrue(uploader.uploadedEvents.isEmpty, "a live crash is not uploaded before beforeSend hands it back")

        exporter.sendBeforeSendData(data: [try handedCrash(handed)])

        XCTAssertEqual(uploader.uploadedKinds, [.live])
        XCTAssertTrue(isCrashEvent(try XCTUnwrap(uploader.uploadedEvents.first)))
    }

    func test_hybridExport_nonCrashError_stillTakesBeforeSendPath() throws {
        var captured: [[String: Any]] = []
        coralogixRum = makeHybridRum { captured.append(contentsOf: $0) }
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader

        let result = exporter.export(spans: [makeErrorSpan(isCrash: false)], explicitTimeout: nil)

        XCTAssertEqual(result, .success)
        XCTAssertTrue(uploader.uploadedEvents.isEmpty,
                      "non-crash errors must not upload before the JS edit")
        XCTAssertEqual(captured.count, 1)
        XCTAssertFalse(exporter.didConfirmCrashUpload(id: "crash-id"))
    }

    func test_hybridExport_returnedCrashWhoseUploadFails_isNotConfirmed() throws {
        let (exporter, uploader, handed) = try startHybrid()
        uploader.result = .failure

        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        exporter.sendBeforeSendData(data: [try handedCrash(handed)])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(uploader.uploadedEvents.count, 1, "the upload must have been attempted, or this proves nothing")
        XCTAssertEqual(exporter.crashUploadOutcome(id: "crash-id"), .failed(counted: true),
                       "the failed upload is answered in full, so the scheduler can retry it")
        XCTAssertFalse(exporter.didConfirmCrashUpload(id: "crash-id"),
                       "a failed upload must keep the purge gate closed so the pending report is retried")
    }

    func test_secondCrashFailingUpload_isNotConfirmed_afterFirstCrashSucceeded() throws {
        // Regression for the process-wide-flag bug: a crash that uploads OK must not
        // let a *later* crash whose upload fails be treated as delivered.
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader

        // Crash A uploads successfully.
        uploader.result = .success
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true, crashEventId: "crash-A")], explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-A"))

        // Crash B's upload fails.
        uploader.result = .failure
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true, crashEventId: "crash-B")], explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()

        XCTAssertFalse(exporter.didConfirmCrashUpload(id: "crash-B"),
                       "B's failed upload must not inherit A's confirmation")
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-A"),
                      "A stays confirmed independently")
    }

    // MARK: - Native path confirmation

    func test_nativeExport_confirmsCrashUpload_onSuccess() throws {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader

        let result = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(result, .success)
        XCTAssertEqual(uploader.uploadedEvents.count, 1)
        XCTAssertTrue(isCrashEvent(try XCTUnwrap(uploader.uploadedEvents.first)))
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-id"))
    }

    // MARK: - flush()

    /// A recovered PLCrashReporter report whose upload succeeds must be confirmed, because
    /// that confirmation is the only thing that purges it from the device. Without it the
    /// report is kept and re-emitted on every launch for the life of the install, while the
    /// backend records the crash every time.
    /// A crash captured in a sampled-out session is recovered on a later, sampled-in launch
    /// still stamped with the crashed session's decision, so the exporter drops it — correctly.
    /// The report must be released all the same: with the handler installed at image load a
    /// sampled-out session now writes a report at all, and an unconfirmed one is re-parsed,
    /// re-emitted and re-dropped on every launch until another crash overwrites it.
    func test_pendingReportFromSampledOutSession_isDroppedButConfirmed_soTheReportIsPurged() throws {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader

        let result = exporter.export(spans: [makePendingReportSpan(crashEventId: "sampled-out-report",
                                                                   sessionSampledIn: false)],
                                     explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(result, .success)
        XCTAssertTrue(uploader.uploadedEvents.isEmpty,
                      "sampling must still drop the span — resolving the report is not delivering it")
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "sampled-out-report"),
                      "a crash the exporter itself declined to send is finished with; the purge gate must open")
    }

    /// The other half of the same rule: when `.errors` is excluded from sampling the recovered
    /// crash is delivered, not dropped, and is confirmed by the upload rather than by policy.
    func test_pendingReportFromSampledOutSession_isDelivered_whenErrorsAreExcludedFromSampling() throws {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: [.errors]))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader

        let result = exporter.export(spans: [makePendingReportSpan(crashEventId: "excluded-report",
                                                                   sessionSampledIn: false)],
                                     explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(result, .success)
        XCTAssertEqual(uploader.uploadedEvents.count, 1)
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "excluded-report"))
    }

    func test_pendingReportUpload_isConfirmed_soTheReportCanBePurged() throws {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        exporter.spanUploader = uploader

        let result = exporter.export(spans: [makePendingReportSpan()], explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(result, .success)
        let uploaded = try XCTUnwrap(uploader.uploadedEvents.first)
        XCTAssertTrue(isCrashEvent(uploaded),
                      "a pending report is reported to the backend as a crash")
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "report-id"),
                      "the SDK must recognise the crash it just uploaded — this is what purges the report")
    }

    /// The confirmation must still be per-report: a failed upload cannot be confirmed, or a
    /// report would be purged before it was ever delivered.
    func test_pendingReportUpload_isNotConfirmed_whenTheUploadFails() throws {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        let uploader = StubUploader()
        uploader.result = .failure
        exporter.spanUploader = uploader

        _ = exporter.export(spans: [makePendingReportSpan(crashEventId: "failed-report")], explicitTimeout: nil)
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(uploader.uploadedEvents.count, 1,
                       "the upload must have been attempted, or this proves nothing")
        XCTAssertFalse(exporter.didConfirmCrashUpload(id: "failed-report"),
                       "an unconfirmed report must stay on disk for the next launch")
    }

    func test_flush_forceExportsQueuedSpans_withoutWaitingForScheduleDelay() throws {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(coralogixRum.coralogixExporter)
        exporter.spanUploader = StubUploader()

        var exportedSpanNames: [String] = []
        CoralogixExporter.testExportCallback = { spans in
            exportedSpanNames.append(contentsOf: spans.map { $0.name })
        }
        defer { CoralogixExporter.testExportCallback = nil }

        coralogixRum.log(severity: .info, message: "queued-before-flush", data: nil, labels: nil)
        XCTAssertTrue(exportedSpanNames.isEmpty,
                      "the span must still be sitting in the batch queue before the flush")

        let flushed = expectation(description: "flush completion")
        coralogixRum.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 10)

        XCTAssertFalse(exportedSpanNames.isEmpty,
                       "flush must drive queued spans into export without waiting for the schedule delay")
    }

    /// A span still queued when the SDK shuts down must not be exported by that instance after a
    /// re-init reopens the upload gate: a stored crash would otherwise go out from the old batch
    /// processor and again from the new instance's own pass.
    func test_shutdownThenReinit_theOldInstanceExportsNothingItHeldAtShutdown() throws {
        let first = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        try XCTUnwrap(first.coralogixExporter).spanUploader = StubUploader()
        let oldProvider = try XCTUnwrap(first.tracerProviderSdk)
        first.log(severity: .info, message: "queued-at-shutdown", data: nil, labels: nil)
        first.shutdown()

        var exportedAfterReinit: [SpanData] = []
        CoralogixExporter.testExportCallback = { spans in exportedAfterReinit.append(contentsOf: spans) }
        defer { CoralogixExporter.testExportCallback = nil }
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        try XCTUnwrap(coralogixRum.coralogixExporter).spanUploader = StubUploader()
        XCTAssertTrue(coralogixRum.isInitialized, "precondition: the re-init reopened the upload gate")

        oldProvider.forceFlush()

        let leaked = exportedAfterReinit.filter {
            $0.attributes[Keys.message.rawValue]?.description == "queued-at-shutdown"
        }
        XCTAssertTrue(leaked.isEmpty, "the old batch processor exported a span it held at shutdown")
    }

    /// A stored crash handed to the wrapper by an instance that then shut down is handed over again
    /// by the next instance's own pass. Whichever answer comes back first, the crash goes out once,
    /// as a stored crash.
    func test_shutdownThenReinit_aStoredCrashTheOldInstanceHandedOver_isSentOnce() throws {
        for oldAnswerFirst in [true, false] {
            let oldHanded = HandedToBeforeSend()
            let old = makeHybridRum(beforeSend: oldHanded.append)
            let oldExporter = try XCTUnwrap(old.coralogixExporter)
            oldExporter.spanUploader = StubUploader()
            _ = oldExporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
            let answerToOld = try handedCrash(oldHanded)
            old.shutdown()

            let (exporter, uploader, handed) = try startHybrid()
            _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
            let answerToNew = try handedCrash(handed)

            for answer in oldAnswerFirst ? [answerToOld, answerToNew] : [answerToNew, answerToOld] {
                exporter.sendBeforeSendData(data: [answer])
            }
            exporter.waitForStoredCrashUploads()

            XCTAssertEqual(uploader.uploadedEvents.count, 1, "old answer first: \(oldAnswerFirst)")
            XCTAssertEqual(uploader.uploadedKinds, [.storedCrash], "old answer first: \(oldAnswerFirst)")
            XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-id"), "old answer first: \(oldAnswerFirst)")
            coralogixRum.shutdown()
        }
    }

    /// `shutdown()` can land after `export` found its exporter live and before the stored crash is
    /// handed over. That hand-over is still the retired instance's: its answer must not send the
    /// crash next to the one the new instance hands over itself.
    func test_shutdownDuringAHandOver_theOldAnswerDoesNotSendTheCrashAgain() throws {
        let oldHanded = HandedToBeforeSend()
        let old = makeHybridRum(beforeSend: oldHanded.append)
        let oldExporter = try XCTUnwrap(old.coralogixExporter)
        oldExporter.spanUploader = StubUploader()
        CoralogixExporter.testExportCallback = { _ in old.shutdown() }
        defer { CoralogixExporter.testExportCallback = nil }
        _ = oldExporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        CoralogixExporter.testExportCallback = nil
        let answerToOld = try handedCrash(oldHanded)

        let (exporter, uploader, handed) = try startHybrid()
        _ = exporter.export(spans: [makeErrorSpan(isCrash: true)], explicitTimeout: nil)
        let answerToNew = try handedCrash(handed)

        exporter.sendBeforeSendData(data: [answerToOld])
        exporter.sendBeforeSendData(data: [answerToNew])
        exporter.waitForStoredCrashUploads()

        XCTAssertEqual(uploader.uploadedKinds, [.storedCrash])
        XCTAssertTrue(exporter.didConfirmCrashUpload(id: "crash-id"))
    }

    /// An export already on the network when the host calls `shutdown()` is not waited for past
    /// the bound, as Android caps its own shutdown at 5 s.
    func test_shutdown_waitsAtMostTheBound_forAnExportAlreadyOnTheNetwork() throws {
        let sdk = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let uploader = HangingLiveUploader()
        try XCTUnwrap(sdk.coralogixExporter).spanUploader = uploader
        defer { uploader.release() }
        sdk.log(severity: .info, message: "on the network at shutdown", data: nil, labels: nil)
        sdk.flush()
        XCTAssertEqual(uploader.entered.wait(timeout: .now() + 10), .success, "precondition: an export is in flight")

        let start = Date()
        sdk.shutdown()
        let elapsed = Date().timeIntervalSince(start)

        // Well under the in-flight request, which hangs here for 30 s; the slack covers the rest
        // of shutdown on a loaded CI runner, measured at 10.2 s in all.
        XCTAssertLessThan(elapsed, CoralogixRum.tracerProviderShutdownTimeout + 15)
        XCTAssertGreaterThanOrEqual(elapsed, CoralogixRum.tracerProviderShutdownTimeout - 0.5,
                                    "shutdown waited for the in-flight export, up to the bound")

        let again = Date()
        sdk.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(again), 0.5, "a repeated shutdown returns at once")
    }

    /// A batch processor still stopping after shutdown's bound, or flushed after a re-init reopened
    /// the process-wide upload gate, must not send anything through the retired exporter.
    func test_aRetiredExporter_sendsNothing_afterAReinitReopensTheGate() throws {
        let first = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let oldExporter = try XCTUnwrap(first.coralogixExporter)
        let oldUploader = CountingUploader()
        oldExporter.spanUploader = oldUploader
        let oldProvider = try XCTUnwrap(first.tracerProviderSdk)
        first.shutdown()

        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        try XCTUnwrap(coralogixRum.coralogixExporter).spanUploader = StubUploader()
        XCTAssertTrue(CoralogixRum.isInitialized, "precondition: the re-init reopened the upload gate")

        let span = makeSamplingSpan(eventType: .log)
        XCTAssertEqual(oldExporter.export(spans: [span], explicitTimeout: nil), .success)
        oldProvider.forceFlush()
        XCTAssertEqual(oldUploader.uploads, 0, "the retired exporter sent a request")
    }

    func test_flush_beforeInit_callsCompletionImmediately() {
        // A CoralogixRum that never completed startup (sampled out) must not hang callers.
        let rum = CoralogixRum(options: makeSamplingOptions(sampleRate: 0, exclude: []))
        CoralogixRum.isInitialized = false

        let flushed = expectation(description: "flush completion")
        rum.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 2)
    }

    /// Spins the run loop until `condition` holds or `timeout` elapses.
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    // MARK: - Recovery switch

    func test_shouldRecoverCrashes_followsTheErrorsSwitch_notSampling() {
        XCTAssertTrue(CoralogixRum.shouldRecoverCrashes(options: makeSamplingOptions(sampleRate: 0, exclude: [])),
                      "A sampled-out launch must still recover crashes left by earlier launches.")
        XCTAssertFalse(CoralogixRum.shouldRecoverCrashes(options: makeSamplingOptions(sampleRate: 100,
                                                                                      exclude: [],
                                                                                      instrumentations: [.errors: false])),
                       "instrumentations[.errors] = false must still mean no crash reporting at all.")
    }

    // MARK: - Screenshots on the crash path

    /// `isCrash` is a caller-supplied flag on a public entry point, and the documented hybrid
    /// path — an RN or Flutter host reporting a JS or Dart fatal — passes it while the native
    /// process carries on. The frame from the moment of failure is the most useful artifact
    /// there is for those, so a live crash report captures one like any other error.
    func test_reportCrash_live_capturesAScreenshot() {
        coralogixRum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        coralogixRum.coralogixExporter?.spanUploader = StubUploader()
        let mockSessionReplay = MockSessionReplay()
        SdkManager.shared.register(sessionReplayInterface: mockSessionReplay)
        defer { SdkManager.shared.register(sessionReplayInterface: nil) }

        coralogixRum.reportError(message: "fatal-js-error",
                                 stackTrace: [],
                                 errorType: "Error",
                                 isCrash: true)

        XCTAssertTrue(waitUntil { mockSessionReplay.captureEventCalledWith != nil },
                      "a live crash report must capture the screen it crashed on")
    }

}

/// Thread-safe collector of the encoded events a hybrid `beforeSendCallBack` receives.
private final class HandedToBeforeSend {
    private let lock = NSLock()
    private var collected: [[String: Any]] = []

    var events: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return collected
    }

    func append(_ batch: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        collected.append(contentsOf: batch)
    }
}

/// The span names a `tracesExporter` receives.
private final class ForwardedSpanNames {
    private let lock = NSLock()
    private var collected: [String] = []

    var names: [String] {
        lock.lock(); defer { lock.unlock() }
        return collected
    }

    func append(_ data: CoralogixTraceExporterData) {
        let names = data.tracesData.resourceSpans.flatMap { $0.scopeSpans }.flatMap { $0.spans }.map { $0.name }
        lock.lock(); defer { lock.unlock() }
        collected.append(contentsOf: names)
    }
}

/// A live upload that stays on the network until released.
private final class HangingLiveUploader: SpanUploading {
    let entered = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)

    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        entered.signal()
        _ = gate.wait(timeout: .now() + 30)
        return .delivered
    }

    func release() {
        for _ in 0..<10 { gate.signal() }
    }
}

/// Counts every request, live or stored crash.
private final class CountingUploader: SpanUploading {
    private let lock = NSLock()
    private var _uploads = 0
    var uploads: Int { lock.lock(); defer { lock.unlock() }; return _uploads }

    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        lock.lock(); _uploads += 1; lock.unlock()
        return .delivered
    }
}
