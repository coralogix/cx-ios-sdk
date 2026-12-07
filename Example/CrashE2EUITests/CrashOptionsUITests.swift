//
//  CrashOptionsUITests.swift
//  CrashE2EUITests
//
//  The customer's options as a stored crash meets them: ignoreErrors, the error switch,
//  beforeSend, sampling, the hybrid round trip, the app version and tracesExporter.
//

import XCTest

final class CrashOptionsUITests: CrashE2ETestCase {

    func testException_ignoreErrorsNamingItInAnotherCase_isNeitherSentNorKept() {
        let options: [String: Any] = ["ignoreErrors": ["nsinvalidargumentexception:.*"]]
        crash("exception", options)
        relaunch(options)
        settle()
        XCTAssertTrue(endpoint.crashes.isEmpty)
        XCTAssertTrue(storedCrashes().isEmpty)
    }

    func testCrashWithErrorsSwitchedOff_isNeitherSentNorKept() {
        let options: [String: Any] = ["errorInstrumentation": false]
        crash("exception", options)
        relaunch(options)
        settle()
        XCTAssertTrue(endpoint.crashes.isEmpty)
        XCTAssertTrue(storedCrashes().isEmpty)
    }

    func testCrashBeforeSendEdits_isSentAsEdited_once() {
        crash("exception", ["crashBeforeSend": "edit"])
        relaunch(["crashBeforeSend": "edit"])
        let crash = awaitCrashes(1)[0]
        XCTAssertEqual(message(crash), "edited in beforeSend")
        settle()
        XCTAssertEqual(endpoint.crashes.count, 1)
    }

    func testExceptionInASampledInSession_isSentByASampledOutLaunch() {
        crash("exception", ["sessionSampleRate": 100])
        relaunch(["sessionSampleRate": 0])
        awaitCrashes(1)
    }

    /// A crash takes the hybrid round trip like any other event: it is sent as the wrapper's
    /// beforeSend handed it back.
    func testHybridCrash_isSentLive_asTheHybridBeforeSendEditedIt() {
        let hybrid: [String: Any] = ["hybridBeforeSend": true, "hybridEdit": true]
        launch(hybrid.merging(["hooks": ["reset"], "actions": ["hybridCrash"]]) { $1 })
        let crash = awaitCrashes(1)[0]
        XCTAssertEqual(message(crash), "edited in hybrid beforeSend")
        relaunch(hybrid)
        settle()
        XCTAssertEqual(endpoint.crashes.count, 1)
    }

    func testExceptionInAHybridApp_isSentOnceByTheNextLaunch_asItsBeforeSendEditedIt() {
        let hybrid: [String: Any] = ["hybridBeforeSend": true, "hybridEdit": true]
        crash("exception", hybrid)
        relaunch(hybrid)
        let crash = awaitCrashes(1)[0]
        XCTAssertEqual(exceptionType(crash), "SIGABRT")
        XCTAssertEqual(message(crash), "edited in hybrid beforeSend")
        settle()
        XCTAssertEqual(endpoint.crashes.count, 1)
        XCTAssertTrue(storedCrashes().isEmpty)
    }

    func testException_isFiledUnderTheAppVersionItHappenedIn() {
        crash("exception", ["appVersion": "crash-old"])
        relaunch(["appVersion": "crash-new"])
        XCTAssertEqual(appVersion(awaitCrashes(1)[0]), "crash-old")
    }

    func testCrashSentTwice_reachesTheAppsTracesExporterOnce() {
        endpoint.answerCrashes([.status(503)])
        crash("exception", ["tracesExporter": true])
        relaunch(["tracesExporter": true])
        awaitCrashes(2, timeout: 60)
        pause(3)
        XCTAssertEqual(app.staticTexts["e2e.forwarded"].label, "1")
    }
}
