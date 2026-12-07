//
//  TvInteractionShapeTests.swift
//  CoralogixRumTests
//

import XCTest
import UIKit
import CoralogixInternal
@testable import Coralogix

/// On tvOS `beforeSend` sees the whole `interaction_context`, `is_masked_element` included, and
/// the event is trimmed to the fields the `tv` schema declares only on upload.
final class TvInteractionShapeTests: XCTestCase {

    private static let tvSchemaKeys: Set<String> = [
        Keys.eventName.rawValue, Keys.targetElement.rawValue, Keys.elementId.rawValue,
        Keys.targetElementInnerText.rawValue, Keys.attributes.rawValue
    ]

    private var rum: CoralogixRum?
    private var directory: URL!
    private var containers: [UIView] = []

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TvInteractionShape-\(UUID().uuidString)")
        ErrorOnlyBuffer.testDirectory = directory
    }

    override func tearDown() {
        rum?.shutdown()
        rum = nil
        CoralogixRum.isInitialized = false
        ErrorOnlyBuffer.testDirectory = nil
        try? FileManager.default.removeItem(at: directory)
        containers.removeAll()
        super.tearDown()
    }

    // MARK: - beforeSend sees the flag, the wire gets the tv shape

    func testTvOS_cxMaskedView_beforeSendSeesFlag_uploadKeepsTvSchemaFields() throws {
        try assertTvFlow(tappedView: maskedKey())
    }

    func testTvOS_secureField_beforeSendSeesFlag_uploadKeepsTvSchemaFields() throws {
        let field = UITextField()
        field.isSecureTextEntry = true
        field.text = "hunter2"

        try assertTvFlow(tappedView: field)
    }

    /// The README recipe: a `beforeSend` rule on the flag drops a masked interaction on tvOS.
    func testTvOS_beforeSendRuleOnFlag_dropsMaskedInteraction() throws {
        var options = makeSamplingOptions(sampleRate: 100, exclude: [])
        options.beforeSend = { cxRum in
            let interaction = cxRum[Keys.interactionContext.rawValue] as? [String: Any]
            return interaction?[Keys.isMaskedElement.rawValue] as? Bool == true ? nil : cxRum
        }
        let (exporter, uploader) = try start(options)

        let masked = UIView()
        masked.cxMask = true
        let plain = UIButton()
        plain.setTitle("OK", for: .normal)
        export(exporter, tapOn: masked)
        export(exporter, tapOn: plain)

        let sent = interactions(uploader)
        XCTAssertEqual(sent.count, 1, "Only the unmasked interaction is sent")
        XCTAssertEqual(sent.first?[Keys.targetElementInnerText.rawValue] as? String, "OK")
    }

    /// iOS sends what `beforeSend` saw: the shaping is tvOS-only.
    func testIOS_uploadKeepsWholeInteractionContext() throws {
        let (exporter, uploader) = try start(makeSamplingOptions(sampleRate: 100, exclude: []), os: "ios")
        let field = UITextField()
        field.isSecureTextEntry = true

        export(exporter, tapOn: field)

        let interaction = try XCTUnwrap(interactions(uploader).first)
        XCTAssertEqual(interaction[Keys.isMaskedElement.rawValue] as? Bool, true)
        XCTAssertEqual(interaction[Keys.elementClasses.rawValue] as? String, "UITextField")
    }

    /// A field a callback adds is not in the `tv` schema either, so it is removed on upload.
    func testTvOS_fieldAddedByBeforeSend_isRemovedOnUpload() throws {
        var options = makeSamplingOptions(sampleRate: 100, exclude: [])
        options.beforeSend = { cxRum in
            var edited = cxRum
            var interaction = cxRum[Keys.interactionContext.rawValue] as? [String: Any] ?? [:]
            interaction["custom_field"] = "added"
            interaction[Keys.elementId.rawValue] = "edited-id"
            edited[Keys.interactionContext.rawValue] = interaction
            return edited
        }
        let (exporter, uploader) = try start(options)

        export(exporter, tapOn: UIButton())

        let interaction = try XCTUnwrap(interactions(uploader).first)
        XCTAssertEqual(interaction[Keys.elementId.rawValue] as? String, "edited-id",
                       "An edit to a declared field still reaches the wire")
        XCTAssertTrue(Set(interaction.keys).isSubset(of: Self.tvSchemaKeys),
                      "Uploaded keys \(interaction.keys.sorted()) must all be declared by the tv schema")
    }

    // MARK: - Other ways out

    /// An interaction held until an error goes out through the drain, not `uploadLive`.
    func testTvOS_heldInteraction_isShapedWhenTheDrainSendsIt() throws {
        let (exporter, uploader) = try start(makeErrorOnlyOptions(sampleRate: 0, alwaysTrack: true))

        export(exporter, tapOn: maskedKey())
        XCTAssertTrue(interactions(uploader).isEmpty, "Held until an error")

        let error = makeSamplingSpan(eventType: .error, extraAttributes: stamped(exporter, [
            Keys.severity.rawValue: .string(String(CoralogixLogSeverity.error.rawValue)),
            Keys.errorMessage.rawValue: .string("boom")
        ]))
        _ = exporter.export(spans: [error], explicitTimeout: nil)
        exporter.errorOnlyDrain.waitUntilSettled()

        let interaction = try XCTUnwrap(interactions(uploader).first, "The drain sends the held interaction")
        XCTAssertTrue(Set(interaction.keys).isSubset(of: Self.tvSchemaKeys),
                      "Uploaded keys \(interaction.keys.sorted()) must all be declared by the tv schema")
        XCTAssertEqual(interaction[Keys.targetElementInnerText.rawValue] as? String, "***")
        XCTAssertNil(interaction[Keys.isMaskedElement.rawValue],
                     "The held copy still had the flag; the drain removes it on upload")
    }

    /// Hybrid: the batch handed to the wrapper carries the flag, what comes back is shaped.
    func testTvOS_hybrid_callbackSeesFlag_returnedEventIsShaped() throws {
        var options = makeSamplingOptions(sampleRate: 100, exclude: [])
        var handed: [[String: Any]] = []
        let handedLock = NSLock()
        options.beforeSendCallBack = { events in
            handedLock.lock(); handed.append(contentsOf: events); handedLock.unlock()
        }
        rum = CoralogixRum(options: options, sdkFramework: .flutter(version: "1.0.0"))
        let exporter = try XCTUnwrap(rum?.coralogixExporter)
        exporter.os = "tvos"
        let uploader = CapturingSpanUploader()
        exporter.spanUploader = uploader

        export(exporter, tapOn: maskedKey())

        handedLock.lock()
        let batch = handed
        handedLock.unlock()
        let event = try XCTUnwrap(batch.first)
        let seen = try XCTUnwrap(Self.interactionContext(of: event))
        XCTAssertEqual(seen[Keys.isMaskedElement.rawValue] as? Bool, true,
                       "The hybrid callback must see is_masked_element on tvOS")

        exporter.sendBeforeSendData(data: batch)

        let sent = try XCTUnwrap(interactions(uploader).first)
        XCTAssertTrue(Set(sent.keys).isSubset(of: Self.tvSchemaKeys),
                      "Uploaded keys \(sent.keys.sorted()) must all be declared by the tv schema")
        XCTAssertEqual(sent[Keys.targetElementInnerText.rawValue] as? String, "***")
    }

    // MARK: - Helpers

    /// A key with text inside a `cxMask` container, so both the flag and the redaction show.
    /// The container is kept for the test: a view holds its superview weakly.
    private func maskedKey() -> UIView {
        let keypad = UIView()
        keypad.cxMask = true
        containers.append(keypad)
        let key = UIButton()
        key.setTitle("7", for: .normal)
        keypad.addSubview(key)
        return key
    }

    private func assertTvFlow(tappedView: UIView, file: StaticString = #filePath, line: UInt = #line) throws {
        var seenFlag: Bool?
        var options = makeSamplingOptions(sampleRate: 100, exclude: [])
        options.beforeSend = { cxRum in
            let interaction = cxRum[Keys.interactionContext.rawValue] as? [String: Any]
            seenFlag = interaction?[Keys.isMaskedElement.rawValue] as? Bool
            return cxRum
        }
        let (exporter, uploader) = try start(options)

        export(exporter, tapOn: tappedView)

        XCTAssertEqual(seenFlag, true, "beforeSend must see is_masked_element on tvOS", file: file, line: line)
        let interaction = try XCTUnwrap(interactions(uploader).first, file: file, line: line)
        XCTAssertTrue(Set(interaction.keys).isSubset(of: Self.tvSchemaKeys),
                      "Uploaded keys \(interaction.keys.sorted()) must all be declared by the tv schema",
                      file: file, line: line)
        XCTAssertEqual(interaction[Keys.targetElementInnerText.rawValue] as? String, "***",
                       "Masked text is still redacted", file: file, line: line)
    }

    private func start(_ options: CoralogixExporterOptions,
                       os: String = "tvos") throws -> (CoralogixExporter, CapturingSpanUploader) {
        let rum = CoralogixRum(options: options)
        self.rum = rum
        let exporter = try XCTUnwrap(rum.coralogixExporter)
        exporter.os = os
        let uploader = CapturingSpanUploader()
        exporter.spanUploader = uploader
        return (exporter, uploader)
    }

    private func export(_ exporter: CoralogixExporter, tapOn view: UIView) {
        let event = TouchEvent(view: view, location: .zero, eventType: .click, scrollDirection: nil)
        let tapObject = TapDataExtractor.extract(from: event)
        let span = makeSamplingSpan(eventType: .userInteraction, extraAttributes: stamped(exporter, [
            Keys.tapObject.rawValue: .string(Helper.convertDictionaryToJsonString(dict: tapObject))
        ]))
        _ = exporter.export(spans: [span], explicitTimeout: nil)
    }

    private func stamped(_ exporter: CoralogixExporter,
                         _ attributes: [String: AttributeValue]) -> [String: AttributeValue] {
        var result = attributes
        for (key, value) in exporter.getSessionManager().sessionSpanAttributes() {
            result[key] = .string(value)
        }
        return result
    }

    private func interactions(_ uploader: CapturingSpanUploader) -> [[String: Any]] {
        uploader.uploadedSpans.compactMap(Self.interactionContext)
    }

    private static func interactionContext(of event: [String: Any]) -> [String: Any]? {
        ((event[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any])?[Keys.interactionContext.rawValue] as? [String: Any]
    }
}
