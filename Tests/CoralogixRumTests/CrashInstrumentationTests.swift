//
//  CrashInstrumentationTests.swift
//
//
//  Created by Coralogix DEV TEAM on 16/07/2026.
//

import XCTest
import CoralogixInternal
@testable import Coralogix

final class CrashInstrumentationTests: XCTestCase {
    private var options: CoralogixExporterOptions!

    override func setUpWithError() throws {
        options = CoralogixExporterOptions(
            coralogixDomain: CoralogixDomain.US2,
            userContext: nil,
            environment: "PROD",
            application: "TestApp-Crash",
            version: "1.0",
            publicKey: "token",
            sessionSampleRate: 100,
            debug: true
        )
    }

    override func tearDownWithError() throws {
        CoralogixRum.isInitialized = false
        options = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    // A crash is recorded on the *next* launch, where the live view is empty this early in
    // init — so makeSpan freezes the empty sentinel onto the crash span. The span must be
    // corrected to the screen the crashed session's record holds, otherwise the crash reports an
    // empty view_context.
    func test_attributeCrashedSession_stampsTheRecordedView_overBlankRelaunchView() throws {
        let rum = CoralogixRum(options: options)

        let span = rum.makeSpan(event: .error, source: .console, severity: .error)
        XCTAssertEqual(frozenViewName(of: span), Keys.undefined.rawValue,
                       "precondition: a relaunch crash span starts with the empty frozen view")

        let record = SessionSnapshotRecord(sessionId: "crashed", errorCount: 0, viewCount: 1, actionCount: 0,
                                           hasRecording: false, viewName: "CheckoutBeforeCrash", viewNumber: 0)
        rum.attribute(span, to: .fixture(counters: record))

        XCTAssertEqual(frozenViewName(of: span), "CheckoutBeforeCrash",
                       "crash span must report the crash-time view, not the blank relaunch view")
    }

    // No screen was ever shown in the crashed session (crash before first appear): there is
    // nothing to recover, so the view stays empty rather than borrowed from the keychain's
    // last screen, which can belong to another session.
    func test_attributeCrashedSession_noRecordedView_keepsEmptyView() throws {
        let rum = CoralogixRum(options: options)
        rum.coralogixExporter?.getViewManager().prevViewName = "ScreenOfAnotherSession"

        let span = rum.makeSpan(event: .error, source: .console, severity: .error)
        rum.attribute(span, to: .fixture())

        XCTAssertEqual(frozenViewName(of: span), Keys.undefined.rawValue,
                       "with no crash-time view on record, the view is left empty")
    }

    // A crash stored by an SDK from before URL masking holds the hybrid route as it was.
    func test_attributeCrashedSession_masksARouteStoredBeforeUrlMasking() throws {
        let rum = CoralogixRum(options: options)
        let span = rum.makeSpan(event: .error, source: .console, severity: .error)
        let record = SessionSnapshotRecord(sessionId: "crashed", errorCount: 0, viewCount: 1, actionCount: 0,
                                           hasRecording: false, viewName: "/reset?token=abc&page=2", viewNumber: 0)
        rum.attribute(span, to: .fixture(counters: record))

        XCTAssertEqual(frozenViewName(of: span), "/reset?token=[REDACTED]&page=2")
        XCTAssertEqual(snapshot(of: span)?.viewName, "/reset?token=[REDACTED]&page=2")
    }

    // Masking uses this launch's options; a name already masked at capture comes out unchanged.
    func test_attributeCrashedSession_appliesThisLaunchsOptions_andLeavesAMaskedNameAsIs() throws {
        options.urlMasking = UrlMaskingOptions(params: ["page"])
        let rum = CoralogixRum(options: options)
        let span = rum.makeSpan(event: .error, source: .console, severity: .error)
        let record = SessionSnapshotRecord(sessionId: "crashed", errorCount: 0, viewCount: 1, actionCount: 0,
                                           hasRecording: false, viewName: "/reset?token=[REDACTED]&page=2",
                                           viewNumber: 0)
        rum.attribute(span, to: .fixture(counters: record))

        XCTAssertEqual(frozenViewName(of: span), "/reset?token=[REDACTED]&page=[REDACTED]")
        XCTAssertEqual(snapshot(of: span)?.errorCount, 1, "the snapshot still reports this crash")
    }

    // A crash in the background is recovered on a launch in the foreground: the span must report the
    // state the record holds, not the one makeSpan froze at relaunch.
    func test_attributeCrashedSession_stampsTheRecordedAppState_overTheRelaunchState() throws {
        let rum = CoralogixRum(options: options)
        rum.coralogixExporter?.getAppStateManager().enterForeground()
        let span = rum.makeSpan(event: .error, source: .crash, severity: .error)
        XCTAssertEqual(frozenIsForeground(of: span), "true", "precondition: the relaunch is in the foreground")

        var record = SessionSnapshotRecord(sessionId: "crashed", errorCount: 0, viewCount: 1, actionCount: 0,
                                           hasRecording: false)
        record.isForeground = false
        rum.attribute(span, to: .fixture(counters: record))

        XCTAssertEqual(frozenIsForeground(of: span), "false",
                       "crash span must report the crash-time state, not the relaunch's")
    }

    // A record written by an SDK that did not keep the state: unknown, so the relaunch's state must
    // not stand in for it.
    func test_attributeCrashedSession_recordWithoutAppState_dropsTheRelaunchState() throws {
        let rum = CoralogixRum(options: options)
        rum.coralogixExporter?.getAppStateManager().enterForeground()
        let span = rum.makeSpan(event: .error, source: .crash, severity: .error)
        XCTAssertEqual(frozenIsForeground(of: span), "true", "precondition: the relaunch is in the foreground")

        let legacy = SessionSnapshotRecord(sessionId: "crashed", errorCount: 0, viewCount: 1, actionCount: 0,
                                           hasRecording: false)
        rum.attribute(span, to: .fixture(counters: legacy))

        XCTAssertNil(frozenIsForeground(of: span), "with no crash-time state on record, the flag is left out")
    }

    private func frozenViewName(of span: any Span) -> String? {
        guard let data = (span as? any ReadableSpan)?.toSpanData() else { return nil }
        return data.attributes[Keys.spanViewName.rawValue]?.description
    }

    private func frozenIsForeground(of span: any Span) -> String? {
        guard let data = (span as? any ReadableSpan)?.toSpanData() else { return nil }
        return data.attributes[Keys.spanIsForeground.rawValue]?.description
    }

    private func snapshot(of span: any Span) -> SessionSnapshotRecord? {
        guard let data = (span as? any ReadableSpan)?.toSpanData(),
              let json = data.attributes[Keys.crashedSnapshot.rawValue]?.description else { return nil }
        return SessionSnapshotRecord(json: json)
    }
}
