//
//  SampledOutExportTests.swift
//
//  End-to-end coverage of what a sampled-out session puts on the wire, matching the browser
//  SDK: with `excludeFromSampling` empty it uploads nothing — not its init, not
//  `session_replay_init` — and with any exclusion the excluded categories and the SDK's own
//  `internal` events are uploaded (except `session_replay_init`, since nothing is recorded), under
//  the normal snapshot rules; a session that later rotates sampled in gets its first snapshot.
//  Drives spans through `CoralogixExporter.export()` and asserts on the encoded `text.cx_rum` payloads a capturing
//  uploader receives, so the snapshot marking is checked as well as the filter.
//

import XCTest
import CoralogixInternal
@testable import Coralogix

final class SampledOutExportTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
    }

    func testSampledOut_nothingExcluded_uploadsNothing() throws {
        let (rum, exporter, uploader) = try makeSampledOutExporter(exclude: [])
        defer { rum.shutdown() }

        _ = exporter.export(spans: [makeSamplingSpan(eventType: .internalKey, sampledIn: false),
                                    makeSessionReplayInitSpan(sampledIn: false),
                                    makeSamplingSpan(eventType: .log, sampledIn: false)],
                            explicitTimeout: nil)
        XCTAssertTrue(uploader.cxRumPayloads().isEmpty,
                      "A sampled-out session with nothing excluded must upload nothing, init and session_replay_init included.")

        // Control through the same exporter and uploader, so the empty capture above is the
        // filter's doing and not a capture path that records nothing.
        _ = exporter.export(spans: [makeSamplingSpan(eventType: .log, sampledIn: true)], explicitTimeout: nil)
        XCTAssertEqual(uploader.cxRumPayloads().compactMap(eventType), [CoralogixEventType.log.rawValue])
    }

    func testSampledOut_withExclusion_uploadsExcludedCategoryAndInternalEvents() throws {
        let (rum, exporter, uploader) = try makeSampledOutExporter(exclude: [.errors])
        defer { rum.shutdown() }

        // Drain the SDK's own init span first: it is the session's first exported event, so it
        // must arrive as the snapshot — and draining it here keeps it from racing the batch below.
        flush()
        let sdkInit = try XCTUnwrap(uploader.cxRumPayloads().first { internalEventName($0) == Keys.initKey.rawValue },
                                    "With an exclusion, the SDK's init event must upload.")
        XCTAssertEqual(sdkInit[Keys.isSnapshotEvent.rawValue] as? Bool, true,
                       "The session's first uploaded event must still be promoted to a snapshot.")

        _ = exporter.export(spans: [makeSessionReplayInitSpan(sampledIn: false),
                                    makeSamplingSpan(eventType: .error, sampledIn: false),
                                    makeSamplingSpan(eventType: .log, sampledIn: false)],
                            explicitTimeout: nil)

        let payloads = uploader.cxRumPayloads()
        let types = payloads.compactMap(eventType)
        XCTAssertTrue(types.contains(CoralogixEventType.error.rawValue), "The excluded category must upload.")
        XCTAssertFalse(types.contains(CoralogixEventType.log.rawValue), "A category not excluded must still drop.")
        XCTAssertFalse(payloads.contains { internalEventName($0) == Keys.sessionReplayInit.rawValue },
                       "Session Replay records nothing in a sampled-out session, so its init must not upload even with an exclusion.")

        // Control: the same span stamped sampled in must upload through this exporter, so the drop
        // above is the filter's doing and not a payload that never encodes the event name.
        _ = exporter.export(spans: [makeSessionReplayInitSpan(sampledIn: true)], explicitTimeout: nil)
        XCTAssertTrue(uploader.cxRumPayloads().contains { internalEventName($0) == Keys.sessionReplayInit.rawValue },
                      "A sampled-in session_replay_init must upload.")
    }

    func testRotationFromSampledOutToSampledIn_firstEventIsSnapshot() throws {
        let (rum, _, uploader) = try makeSampledOutExporter(exclude: [])
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let sampledOutSessionId = sessionManager.sessionMetadata?.sessionId

        rum.log(severity: .info, message: "sampled-out log")
        flush()
        XCTAssertTrue(uploader.cxRumPayloads().isEmpty,
                      "Nothing from the sampled-out session uploads, the SDK's own init included.")

        sessionManager.samplingRoller = { true }
        rum.createNewSession()
        XCTAssertTrue(sessionManager.isSessionSampledIn, "Precondition: the rotation rolled sampled in.")
        let sampledInSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        XCTAssertNotEqual(sampledInSessionId, sampledOutSessionId, "Precondition: the rotation started a new session.")

        rum.log(severity: .info, message: "sampled-in log")
        flush()

        let payloads = uploader.cxRumPayloads()
        let first = try XCTUnwrap(payloads.first, "The sampled-in session must upload.")
        XCTAssertEqual(sessionId(first), sampledInSessionId)
        XCTAssertEqual(first[Keys.isSnapshotEvent.rawValue] as? Bool, true,
                       "The first event of the session that rotated in must be a snapshot.")
        XCTAssertTrue(payloads.contains { eventType($0) == CoralogixEventType.log.rawValue && sessionId($0) == sampledInSessionId },
                      "The log sent after the rotation must upload under the new session.")
    }

    func testRotationFromSampledOutToSampledIn_nothingExcluded_uploadsOneInitUnderNewSession() throws {
        let (rum, _, uploader) = try makeSampledOutExporter(exclude: [])
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)

        flush()
        XCTAssertTrue(uploader.cxRumPayloads().isEmpty, "Precondition: the sampled-out session's init is dropped.")

        sessionManager.samplingRoller = { true }
        let rotatedAt = Date().timeIntervalSince1970.milliseconds
        rum.createNewSession()
        let sampledIn = try XCTUnwrap(sessionManager.sessionMetadata)
        flush()

        XCTAssertEqual(initSessionIds(uploader), [sampledIn.sessionId],
                       "The first sampled-in session must report exactly one init, under its own id.")

        let initPayload = try XCTUnwrap(uploader.cxRumPayloads().first { internalEventName($0) == Keys.initKey.rawValue })
        let session = try XCTUnwrap(initPayload[Keys.sessionContext.rawValue] as? [String: Any])
        // The span stamps the creation date in whole seconds.
        XCTAssertEqual(session[Keys.sessionCreationDate.rawValue] as? Int,
                       Int(sampledIn.sessionCreationDate) * 1000,
                       "The init must carry the new session's creation date.")
        XCTAssertEqual(session[Keys.isSessionSampledIn.rawValue] as? Bool, true)
        let timestamp = try XCTUnwrap(initPayload[Keys.timestamp.rawValue] as? Int)
        XCTAssertGreaterThanOrEqual(timestamp, rotatedAt,
                                    "The init must be timed at the rotation, not at SDK startup.")
    }

    func testRotationFromSampledOutToSampledIn_withExclusion_uploadsInitForEachSession() throws {
        let (rum, _, uploader) = try makeSampledOutExporter(exclude: [.errors])
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let sampledOutSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)

        sessionManager.samplingRoller = { true }
        rum.createNewSession()
        let sampledInSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        flush()

        XCTAssertEqual(Set(initSessionIds(uploader)), [sampledOutSessionId, sampledInSessionId],
                       "The sampled-out session's init still uploads, and the sampled-in session gets its own.")
    }

    func testRepeatedRotations_afterSampledOutStart_uploadAnInitForEverySampledInSession() throws {
        let (rum, _, uploader) = try makeSampledOutExporter(exclude: [])
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)

        sessionManager.samplingRoller = { true }
        rum.createNewSession()
        let firstSampledInSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        sessionManager.samplingRoller = { false }
        rum.createNewSession()
        sessionManager.samplingRoller = { true }
        rum.createNewSession()
        let secondSampledInSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        flush()

        XCTAssertEqual(initSessionIds(uploader), [firstSampledInSessionId, secondSampledInSessionId],
                       "Every sampled-in session reports its own init; the sampled-out one in between is dropped.")
    }

    func testSampledInStart_everyRotationUploadsItsOwnInit() throws {
        let (rum, uploader) = try makeSampledInExporter()
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let firstSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)

        rum.createNewSession()
        let secondSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        rum.createNewSession()
        let thirdSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        flush()

        XCTAssertEqual(initSessionIds(uploader), [firstSessionId, secondSessionId, thirdSessionId],
                       "Each session must report init once, under its own id.")
    }

    func testMaxSessionDurationRotation_uploadsInitForTheNewSession() throws {
        let (rum, uploader) = try makeSampledInExporter()
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let firstSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        var metadata = try XCTUnwrap(sessionManager.sessionMetadata)
        metadata.sessionCreationDate = Date().addingTimeInterval(-3601).timeIntervalSince1970
        sessionManager.sessionMetadata = metadata

        let rotatedSessionId = try XCTUnwrap(sessionManager.getSessionMetadata()?.sessionId)
        XCTAssertNotEqual(rotatedSessionId, firstSessionId, "Precondition: the hour-old session rotated.")
        flush()

        XCTAssertEqual(initSessionIds(uploader), [firstSessionId, rotatedSessionId],
                       "The session the maximum duration started must report its own init.")
    }

    func testIdleTimeoutRotation_uploadsInitForTheNewSession() throws {
        let (rum, uploader) = try makeSampledInExporter()
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let firstSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)

        sessionManager.lastActivity = Date().addingTimeInterval(-16 * 60)
        sessionManager.updateActivityTime()
        let resumedSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        XCTAssertNotEqual(resumedSessionId, firstSessionId, "Precondition: activity after idle rotated the session.")
        flush()

        XCTAssertEqual(initSessionIds(uploader), [firstSessionId, resumedSessionId],
                       "The session that activity after idle started must report its own init.")
    }

    func testRotatedSessionInit_reportsTheUserSetSinceStart_notThePreviousOne() throws {
        let (rum, uploader) = try makeSampledInExporter()
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let firstSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        rum.setUserContext(userContext: makeUser(email: "first@example.com"))
        flush()

        // The app switches user and starts a new session for them.
        rum.setUserContext(userContext: makeUser(email: "second@example.com"))
        rum.createNewSession()
        let secondSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        flush()

        XCTAssertEqual(initUserEmail(uploader, sessionId: firstSessionId), "first@example.com")
        XCTAssertEqual(initUserEmail(uploader, sessionId: secondSessionId), "second@example.com",
                       "The new session's init must report the current user, not the previous one.")
    }

    func testRotationLandingBeforeAnotherRotationsInit_sendsOneInitForTheLiveSession() throws {
        let (rum, uploader) = try makeSampledInExporter()
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        let firstSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)

        // The session-changed callback fires before the one that sends init, so a rotation started
        // from it lands after the outer rotation announced its session and before that one's init.
        let replayCallback = sessionManager.sessionChangedCallback
        var rotatedFromCallback = false
        sessionManager.sessionChangedCallback = { sessionId in
            replayCallback?(sessionId)
            guard !rotatedFromCallback else { return }
            rotatedFromCallback = true
            rum.createNewSession()
        }
        rum.createNewSession()
        let liveSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        flush()

        XCTAssertTrue(rotatedFromCallback, "Precondition: a second rotation landed inside the first.")
        XCTAssertEqual(initSessionIds(uploader), [firstSessionId, liveSessionId],
                       "The init goes to the session its span is stamped with, once, not to the one the outer rotation announced.")
    }

    func testRotationCallbackWithoutRotation_doesNotSendASecondInit() throws {
        let (rum, uploader) = try makeSampledInExporter()
        defer { rum.shutdown() }
        let firstSessionId = try XCTUnwrap(rum.sessionManager?.sessionMetadata?.sessionId)

        // A late or repeated callback for a session that already reported init.
        rum.emitInitSpanOnRotation()
        flush()

        XCTAssertEqual(initSessionIds(uploader), [firstSessionId],
                       "A session must never report init twice.")
    }

    func testRotationWhileIdle_leavesInitForTheRotationThatEndsTheIdle() throws {
        let (rum, _, uploader) = try makeSampledOutExporter(exclude: [])
        defer { rum.shutdown() }
        let sessionManager = try XCTUnwrap(rum.sessionManager)

        sessionManager.samplingRoller = { true }
        sessionManager.lastActivity = Date().addingTimeInterval(-20 * 60)
        XCTAssertTrue(sessionManager.isIdle, "Precondition: the session is idle.")
        rum.createNewSession()

        sessionManager.updateActivityTime()
        let activeSessionId = try XCTUnwrap(sessionManager.sessionMetadata?.sessionId)
        flush()

        XCTAssertEqual(initSessionIds(uploader), [activeSessionId],
                       "An idle rotation's init would never export, so it must go to the rotation that ends the idle.")
    }

    func testRotationAfterShutdown_doesNotSendInit() throws {
        let (rum, _, _) = try makeSampledOutExporter(exclude: [])
        XCTAssertEqual(rum.initSpanState, .active, "Precondition: startup sent its init.")
        let startupInitSessionId = rum.lastInitSessionId

        rum.shutdown()
        // A rotation callback captured before shutdown cleared it.
        rum.emitInitSpanOnRotation()

        XCTAssertEqual(rum.initSpanState, .retired, "After shutdown no rotation may send an init.")
        XCTAssertEqual(rum.lastInitSessionId, startupInitSessionId, "No init may be claimed after shutdown.")
    }

    // MARK: - Navigation and life-cycle categories

    /// The two categories iOS gained for Android parity. Before them, a sampled-out iOS session had
    /// no way to keep navigation or life-cycle events flowing while an Android one did.
    func testSampledOut_excludingNavigationOrLifecycle_uploadsThatCategory() throws {
        for (excluded, eventType) in [(ExcludableInstrumentation.navigation, CoralogixEventType.navigation),
                                      (ExcludableInstrumentation.lifecycle, CoralogixEventType.lifeCycle)] {
            CoralogixRum.isInitialized = false
            let (rum, exporter, uploader) = try makeSampledOutExporter(exclude: [excluded])
            defer { rum.shutdown() }

            _ = exporter.export(spans: [makeSamplingSpan(eventType: eventType, sampledIn: false),
                                        makeSamplingSpan(eventType: .log, sampledIn: false)],
                                explicitTimeout: nil)

            let types = uploader.cxRumPayloads().compactMap(self.eventType)
            XCTAssertTrue(types.contains(eventType.rawValue),
                          "exclude=[.\(excluded.rawValue)] must upload \(eventType.rawValue) on a sampled-out session.")
            XCTAssertFalse(types.contains(CoralogixEventType.log.rawValue),
                           "exclude=[.\(excluded.rawValue)] must not let an unexcluded category through.")
        }
    }

    // MARK: - Helpers

    private func initSessionIds(_ uploader: CapturingSpanUploader) -> [String?] {
        uploader.cxRumPayloads().filter { internalEventName($0) == Keys.initKey.rawValue }.map(sessionId)
    }

    private func initUserEmail(_ uploader: CapturingSpanUploader, sessionId expected: String) -> String? {
        let inits = uploader.cxRumPayloads().filter {
            internalEventName($0) == Keys.initKey.rawValue && sessionId($0) == expected
        }
        XCTAssertEqual(inits.count, 1, "Session \(expected) must report exactly one init.")
        let data = (inits.first?[Keys.internalContext.rawValue] as? [String: Any])?[Keys.data.rawValue] as? [String: Any]
        return (data?[Keys.userContext.rawValue] as? [String: Any])?[Keys.userEmail.rawValue] as? String
    }

    private func makeUser(email: String) -> UserContext {
        UserContext(userId: email, userName: "user", userEmail: email, userMetadata: [:])
    }

    /// Startup's init is still queued in the batch processor here, so it reaches the capturing uploader.
    private func makeSampledInExporter() throws -> (CoralogixRum, CapturingSpanUploader) {
        let rum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
        let exporter = try XCTUnwrap(rum.coralogixExporter)
        let uploader = CapturingSpanUploader()
        exporter.spanUploader = uploader
        return (rum, uploader)
    }

    private func makeSampledOutExporter(exclude: Set<ExcludableInstrumentation>) throws
        -> (CoralogixRum, CoralogixExporter, CapturingSpanUploader) {
        let rum = CoralogixRum(options: makeSamplingOptions(sampleRate: 0, exclude: exclude))
        let exporter = try XCTUnwrap(rum.coralogixExporter)
        let uploader = CapturingSpanUploader()
        exporter.spanUploader = uploader
        return (rum, exporter, uploader)
    }

    /// Pushes spans still queued in the batch processor through `export()`.
    private func flush() {
        Thread.sleep(forTimeInterval: 0.3)
        (OpenTelemetry.instance.tracerProvider as? TracerProviderSdk)?.forceFlush(timeout: 3)
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func makeSessionReplayInitSpan(sampledIn: Bool) -> SpanData {
        makeSamplingSpan(eventType: .internalKey, sampledIn: sampledIn, extraAttributes: [
            Keys.internalEventType.rawValue: AttributeValue(Keys.sessionReplayInit.rawValue),
            Keys.internalEventData.rawValue: AttributeValue(Helper.convertDictionaryToJsonString(dict: ["maskAllTexts": true]))
        ])
    }

    private func eventType(_ cxRum: [String: Any]) -> String? {
        (cxRum[Keys.eventContext.rawValue] as? [String: Any])?[Keys.type.rawValue] as? String
    }

    private func sessionId(_ cxRum: [String: Any]) -> String? {
        (cxRum[Keys.sessionContext.rawValue] as? [String: Any])?[Keys.sessionId.rawValue] as? String
    }

    private func internalEventName(_ cxRum: [String: Any]) -> String? {
        (cxRum[Keys.internalContext.rawValue] as? [String: Any])?[Keys.event.rawValue] as? String
    }
}
