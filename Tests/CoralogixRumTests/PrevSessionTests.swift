//
//  PrevSessionTests.swift
//  CoralogixRumTests
//
//  Every event of a session that followed another carries `session_context.prev_session`: the
//  session that just ended, in the browser SDK's shape.
//

import XCTest
import CrashReporter
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif
@_spi(RumBus) @testable import Coralogix

final class PrevSessionTests: XCTestCase {
    /// Spelled out: the backend and the session page read these exact names.
    private enum Wire {
        static let prevSession = "prev_session"
        static let sessionId = "session_id"
        static let creationDate = "session_creation_date"
        static let hasRecording = "hasRecording"
        static let hasScreenshot = "hasScreenshot"
    }

    private struct Identity: Equatable {
        let id: String
        let creationMillis: Int
    }

    private var rum: CoralogixRum?
    private var savedCrashSession: [String: Any]?

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
        savedCrashSession = CRXCrashContext.sections[Keys.crashContextSession.rawValue] as? [String: Any]
    }

    override func tearDown() {
        rum?.shutdown()
        rum = nil
        CoralogixRum.drainBus()
        CoralogixRum.isInitialized = false
        CoralogixRum.mobileSDK = MobileSDK()
        CRXCrashContext.setSection(Keys.crashContextSession.rawValue, value: savedCrashSession)
        super.tearDown()
    }

    // MARK: - Rotations

    func test_createNewSession_everyEventCarriesTheEndedSession() throws {
        let (sdk, manager) = try start()
        let ended = try identity(of: manager)

        sdk.createNewSession()

        let events: [CoralogixEventType] = [.error, .log, .networkRequest, .userInteraction, .navigation,
                                            .mobileVitals, .lifeCycle, .customSpan, .internalKey]
        for event in events {
            let session = try sessionContext(ofEvent: event, in: sdk)
            XCTAssertNotEqual(session[Wire.sessionId] as? String, ended.id, event.rawValue)
            XCTAssertEqual(try prevIdentity(in: session), ended, event.rawValue)
        }
    }

    func test_activityAfterIdle_carriesTheIdleSession() throws {
        let (sdk, manager) = try start()
        let ended = try identity(of: manager)
        manager.lastActivity = Date().addingTimeInterval(-(16 * 60))

        NotificationCenter.default.post(name: .cxRumNotificationUserActions, object: nil)

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), ended)
    }

    func test_theHourLimit_carriesTheExpiredSession() throws {
        let (sdk, manager) = try start()
        let expired = try expireLiveSession(of: manager)

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), expired)
    }

    /// The session just ended, not the one before it.
    func test_aThirdSession_carriesTheSecond_notTheFirst() throws {
        let (sdk, manager) = try start()
        sdk.createNewSession()
        let second = try identity(of: manager)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), second)
    }

    // MARK: - The first session of a launch

    func test_theFirstSessionOfALaunch_hasNone() throws {
        let (sdk, manager) = try start()

        let session = try sessionContext(in: sdk)

        XCTAssertEqual(session[Wire.sessionId] as? String, try identity(of: manager).id)
        XCTAssertNil(session[Wire.prevSession])
    }

    /// As in the browser: a new init starts with no previous session, so two users are not linked.
    func test_initAfterShutdown_hasNone_untilTheNextRotation() throws {
        let (sdk, manager) = try start()
        let beforeShutdown = try identity(of: manager)
        sdk.shutdown()

        let (again, secondManager) = try start()
        let first = try identity(of: secondManager)
        let session = try sessionContext(in: again)
        XCTAssertNotEqual(first, beforeShutdown)
        XCTAssertEqual(session[Wire.sessionId] as? String, first.id)
        XCTAssertNil(session[Wire.prevSession])

        again.createNewSession()
        XCTAssertEqual(try prevIdentity(in: sessionContext(in: again)), first)
    }

    // MARK: - Sessions that started while the user was away

    /// Nothing was sent in it, so a link to it would open an empty page.
    func test_aSessionStartedWhileAway_withNoEvent_isPassedOver_whenTheUserReturns() throws {
        let (sdk, manager) = try start()
        record(manager)
        let seen = try passAnHourAway(manager)
        let unseen = try identity(of: manager)
        XCTAssertNotEqual(unseen.id, seen.id, "the hour limit must have started a session")

        manager.updateActivityTime()

        let session = try sessionContext(in: sdk)
        XCTAssertNotEqual(session[Wire.sessionId] as? String, unseen.id)
        XCTAssertEqual(try prevIdentity(in: session), seen)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
    }

    /// What it sent is shown, so passing over it would lose it from the chain.
    func test_aSessionStartedWhileAway_thatSentAnEvent_isNamed_andNamesTheOneTheUserLeft() throws {
        let (sdk, manager) = try start()
        let left = try passAnHourAway(manager)
        let away = try identity(of: manager)
        let event = try spanData(in: sdk)
        XCTAssertEqual(try prevIdentity(in: sessionContext(of: event, in: sdk)), left)
        export(event, from: sdk)

        manager.updateActivityTime()

        let session = try sessionContext(in: sdk)
        XCTAssertNotEqual(session[Wire.sessionId] as? String, away.id, "the return must have started a session")
        XCTAssertEqual(try prevIdentity(in: session), away)
    }

    func test_aSessionStartedWhileAway_whoseEventBeforeSendDropped_isPassedOver() throws {
        let (sdk, manager) = try start(beforeSend: { cxRum in
            (cxRum[Keys.eventContext.rawValue] as? [String: Any])?[Keys.type.rawValue] as? String == CoralogixEventType.error.rawValue ? nil : cxRum
        })
        let left = try passAnHourAway(manager)
        export(try errorSpan(in: sdk), from: sdk)

        manager.updateActivityTime()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), left)
    }

    /// Its event can still wait in the batch when the user returns.
    func test_anEventOfASessionStartedWhileAway_exportedAfterTheReturn_makesItTheNamedOne() throws {
        let (sdk, manager) = try start()
        try passAnHourAway(manager)
        let away = try identity(of: manager)
        let event = try spanData(in: sdk)
        manager.updateActivityTime()

        export(event, from: sdk)

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), away)
    }

    /// Two sessions sent nothing when they ended, and the event of the first one still goes out.
    func test_anEventExportedAfterAnotherSessionThatSentNothing_makesItsSessionTheNamedOne() throws {
        let (sdk, manager) = try start()
        try passAnHourAway(manager)
        let away = try identity(of: manager)
        let event = try spanData(in: sdk)
        try passAnHourAway(manager)
        manager.updateActivityTime()

        export(event, from: sdk)

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), away)
    }

    /// The session the user left is two back by then, and still the one that is named.
    func test_aRecordingOfTheSessionTheUserLeft_reportedAfterTheReturn_stillCounts() throws {
        let (sdk, manager) = try start()
        let left = try passAnHourAway(manager)
        manager.updateActivityTime()

        replayRecorded(left.id)

        let session = try sessionContext(in: sdk)
        XCTAssertEqual(try prevIdentity(in: session), left)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
        XCTAssertEqual(session[Wire.hasRecording] as? Bool, false, "nothing of the live session was recorded")
    }

    func test_severalSessionsStartedWhileAway_withNoEvent_areAllPassedOver() throws {
        let (sdk, manager) = try start()
        let seen = try passAnHourAway(manager)
        try passAnHourAway(manager)

        manager.updateActivityTime()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), seen)
    }

    /// The session the return itself starts is a seen one, though the user was away until then.
    func test_theSessionAReturnStarts_isNamedByTheNextOne() throws {
        let (sdk, manager) = try start()
        try passAnHourAway(manager)
        manager.updateActivityTime()
        let returned = try identity(of: manager)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), returned)
    }

    /// The user is away, and work in the background reads the session after its hour is over.
    /// Returns the session that ended.
    @discardableResult
    private func passAnHourAway(_ manager: SessionManager) throws -> Identity {
        let twoHoursAgo = Date().addingTimeInterval(-(2 * 60 * 60))
        manager.lastActivity = twoHoursAgo
        manager.userLastSeen = twoHoursAgo
        let ended = try expireLiveSession(of: manager)
        XCTAssertNotEqual(manager.getSessionMetadata()?.sessionId, ended.id)
        return ended
    }

    // MARK: - Recording flags

    func test_aRecordedSession_isMarkedRecorded_inTheNextOne() throws {
        let (sdk, manager) = try start()
        record(manager)

        sdk.createNewSession()

        let session = try sessionContext(in: sdk)
        XCTAssertEqual(session[Wire.hasRecording] as? Bool, false, "the new session has none of its own yet")
        let prev = try prevSession(in: session)
        XCTAssertEqual(prev[Wire.hasRecording] as? Bool, true)
        XCTAssertEqual(prev[Wire.hasScreenshot] as? Bool, true, "a recording is made of screenshots")
    }

    func test_aSessionWithNoRecording_isMarkedSo_andNothingElseIsSent() throws {
        let (sdk, manager) = try start()

        sdk.createNewSession()
        record(manager)

        let prev = try prevSession(in: sessionContext(in: sdk))
        XCTAssertEqual(prev[Wire.hasRecording] as? Bool, false, "the live session's recording is not the ended one's")
        XCTAssertEqual(prev[Wire.hasScreenshot] as? Bool, false)
        XCTAssertEqual(Set(prev.keys), [Wire.sessionId, Wire.creationDate, Wire.hasRecording, Wire.hasScreenshot])
    }

    /// Session replay can report a recording after its session ended.
    func test_aRecordingReportedAfterTheRotation_marksTheSessionItRecorded_notTheLiveOne() throws {
        let (sdk, manager) = try start()
        let recorded = try identity(of: manager)
        sdk.createNewSession()

        replayRecorded(recorded.id)

        let session = try sessionContext(in: sdk)
        XCTAssertEqual(try prevIdentity(in: session), recorded)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
        XCTAssertEqual(session[Wire.hasRecording] as? Bool, false, "nothing of the live session was recorded")
        XCTAssertEqual(manager.lastPublishedCrashStamp?.prevSession?.hasRecording, true,
                       "a crash now must carry it too")
    }

    // MARK: - A session that sent nothing

    func test_aSampledOutSession_isPassedOver() throws {
        let (sdk, manager) = try start()
        let sent = try identity(of: manager)
        sdk.createNewSession()
        manager.setSessionSampledIn(false)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), sent)
    }

    func test_afterASampledOutFirstSession_thereIsNone() throws {
        let (sdk, manager) = try start()
        manager.setSessionSampledIn(false)

        sdk.createNewSession()

        let session = try sessionContext(in: sdk)
        XCTAssertEqual(session[Wire.sessionId] as? String, try identity(of: manager).id)
        XCTAssertNil(session[Wire.prevSession])
    }

    /// With a type excluded from sampling the session's init goes out too, but it is not shown anywhere.
    func test_aSampledOutSession_isNamedOnlyOnceItSentMoreThanItsInit() throws {
        let (sdk, manager) = try startSampledOut(exclude: [.errors])
        export(try spanData(ofEvent: .internalKey, in: sdk), from: sdk)
        sdk.createNewSession()
        XCTAssertNil(try sessionContext(in: sdk)[Wire.prevSession], "the first one sent only its init")
        let withError = try identity(of: manager)
        export(try errorSpan(in: sdk), from: sdk)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), withError)
    }

    func test_anEventOfASampledOutSession_exportedAfterItEnded_makesItTheNamedOne() throws {
        let (sdk, manager) = try startSampledOut(exclude: [.errors])
        let ended = try identity(of: manager)
        let error = try errorSpan(in: sdk)
        sdk.createNewSession()

        export(error, from: sdk)

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), ended)
    }

    /// A hybrid wrapper decides what goes out: only what its beforeSend hands back counts.
    func test_aSampledOutSession_whoseEventTheWrapperHandsBack_isNamed_andWhoseEventItDrops_isNot() throws {
        var handedOver: [[String: Any]] = []
        let (sdk, manager) = try startSampledOut(exclude: [.errors], beforeSendCallBack: { handedOver = $0 })
        export(try errorSpan(in: sdk), from: sdk)
        XCTAssertEqual(handedOver.count, 1)
        sdk.createNewSession()
        XCTAssertNil(try sessionContext(in: sdk)[Wire.prevSession], "never handed back")
        let handedBack = try identity(of: manager)
        export(try errorSpan(in: sdk), from: sdk)
        sdk.sendBeforeSendData(handedOver)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), handedBack)
    }

    func test_aSessionHeldForAnError_isNamedOnlyOnceItHadOne() throws {
        let (sdk, manager) = try startHeldForErrors()
        sdk.createNewSession()
        XCTAssertNil(try sessionContext(in: sdk)[Wire.prevSession], "the first one sent nothing")
        let withError = try identity(of: manager)
        export(try errorSpan(in: sdk), from: sdk)

        sdk.createNewSession()
        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), withError)

        sdk.createNewSession()
        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), withError, "the one between had no error")
    }

    /// The error can still wait in the batch when the session changes.
    func test_anErrorExportedAfterItsSessionEnded_makesThatSessionTheNamedOne() throws {
        let (sdk, manager) = try startHeldForErrors()
        let ended = try identity(of: manager)
        let error = try errorSpan(in: sdk)
        sdk.createNewSession()

        export(error, from: sdk)

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), ended)
        XCTAssertEqual(manager.lastPublishedCrashStamp?.prevSession?.id, ended.id, "a crash of this session names it too")
    }

    func test_aRecordingOfTheLiveSession_marksIt() throws {
        let (sdk, manager) = try start()

        replayRecorded(try identity(of: manager).id)

        XCTAssertEqual(try sessionContext(in: sdk)[Wire.hasRecording] as? Bool, true)
    }

    /// A second rotation before the first one's callbacks ran must not hand A's recording to B.
    func test_aRotationInsideARotationsCallback_doesNotInheritTheRecording() throws {
        let manager = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
        record(manager)
        var rotatedAgain = false
        manager.sessionEndedCallback = {
            guard !rotatedAgain else { return }
            rotatedAgain = true
            manager.setupSessionMetadata()
        }

        manager.setupSessionMetadata()

        XCTAssertTrue(rotatedAgain)
        XCTAssertEqual(manager.lastPublishedCrashStamp?.prevSession?.hasRecording, false)
    }

    // MARK: - Late events

    func test_anEventExportedAfterARotation_keepsItsOwnPrevSession() throws {
        let (sdk, manager) = try start()
        let first = try identity(of: manager)
        sdk.createNewSession()
        let span = try spanData(in: sdk)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(of: span, in: sdk)), first)
    }

    /// A hybrid request reported once its session is over belongs to it, and so does its link.
    func test_aRequestReportedInAnEndedSession_carriesThatSessionsPrevSession() throws {
        let (sdk, manager) = try start()
        let first = try identity(of: manager)
        record(manager)
        sdk.createNewSession()
        let startSession = try identity(of: manager)
        sdk.createNewSession()

        let span = sdk.makeSpan(event: .networkRequest, source: nil, severity: .info)
        for attribute in try XCTUnwrap(manager.startSessionSpanAttributes(startSession.id)) {
            span.setAttribute(key: attribute.key, value: attribute.value)
        }
        span.end()
        let session = try sessionContext(of: try data(of: span), in: sdk)

        XCTAssertEqual(session[Wire.sessionId] as? String, startSession.id)
        XCTAssertEqual(try prevIdentity(in: session), first)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
    }

    /// Both identities are read in one step, so no event pairs a session with another one's link.
    func test_concurrentRotations_neverMixTwoSessions() throws {
        let (_, manager) = try start()
        let lock = NSLock()
        var linked: [String: Set<String>] = [:]

        DispatchQueue.concurrentPerform(iterations: 400) { index in
            if index % 8 == 0 { manager.setupSessionMetadata() }
            let stamp = Dictionary(uniqueKeysWithValues: manager.sessionSpanAttributes())
            guard let id = stamp[Keys.sessionId.rawValue] else { return }
            lock.lock()
            linked[id, default: []].insert(stamp[Keys.prevSessionId.rawValue] ?? "none")
            lock.unlock()
        }

        let mixed = linked.filter { $0.value.count != 1 || $0.value.contains($0.key) }
        XCTAssertTrue(mixed.isEmpty, "\(mixed)")
        XCTAssertLessThanOrEqual(linked.values.filter { $0 == ["none"] }.count, 1, "only the first session has no link")
    }

    // MARK: - Recovered crashes

    func test_aCrashRecoveredOnTheNextLaunch_carriesTheCrashedSessionsPrevSession() throws {
        let (sdk, manager) = try start()
        let before = try identity(of: manager)
        record(manager)
        sdk.createNewSession()
        let crashed = try identity(of: manager)
        let crash = CrashReportMapper.map(PLCrashReportReader(report: try CrashContextTests.liveReport()))
        sdk.shutdown()

        let session = try relaunchedSessionContext(of: crash)

        XCTAssertEqual(session[Wire.sessionId] as? String, crashed.id, "Precondition: filed under the crashed session")
        XCTAssertEqual(try prevIdentity(in: session), before)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasScreenshot] as? Bool, true)
    }

    func test_aCrashInAFirstSession_hasNone_whateverTheRelaunchCarries() throws {
        CrashContextSession.write(.init(sessionId: "crashed", creationDate: 1_700_000_000, sampledIn: true))
        let crash = CrashReportMapper.map(PLCrashReportReader(report: try CrashContextTests.liveReport()))

        let session = try relaunchedSessionContext(of: crash)

        XCTAssertEqual(session[Wire.sessionId] as? String, "crashed")
        XCTAssertNil(session[Wire.prevSession])
    }

    /// A fatal hang and a React Native fatal both keep the live session as `liveCrashSession` has it.
    func test_aStoredHangOrJsFatal_carriesItsSessionsPrevSession() throws {
        let (sdk, manager) = try start()
        let before = try identity(of: manager)
        sdk.createNewSession()
        let stored = StoredCrashRecord(crashId: "anr", kind: .anr, crashTime: Date(), failedUploads: 0,
                                       session: try XCTUnwrap(sdk.liveCrashSession),
                                       counters: .empty(sessionId: try identity(of: manager).id))
        let read = try JSONDecoder().decode(StoredCrashRecord.self, from: JSONEncoder().encode(stored))
        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(ofCrash: read, in: sdk)), before)
    }

    func test_aRecordStoredByAnEarlierVersion_isStillSent_withNone() throws {
        let json = #"""
        {"crashId":"old","kind":"native","crashTime":0,"failedUploads":0,
         "session":{"id":"crashed","creationDate":1700000000,"sampledIn":true},
         "counters":{"sessionId":"crashed","errorCount":0,"viewCount":0,"actionCount":0,"hasRecording":false}}
        """#
        let record = try JSONDecoder().decode(StoredCrashRecord.self, from: Data(json.utf8))
        let (sdk, _) = try start()
        sdk.createNewSession()

        let session = try sessionContext(ofCrash: record, in: sdk)

        XCTAssertEqual(session[Wire.sessionId] as? String, "crashed")
        XCTAssertNil(session[Wire.prevSession], "the relaunch's own link is not the crashed session's")
    }

    // MARK: - beforeSend

    func test_beforeSend_doesNotSeeIt_andCannotChangeOrRemoveIt() throws {
        let edits: [String: ([String: Any]) -> [String: Any]] = [
            "forged": { $0.merging([Wire.prevSession: [Wire.sessionId: "forged"]]) { _, new in new } },
            "removed": { $0.filter { $0.key != Wire.prevSession } }
        ]
        for (name, edit) in edits {
            var seen: [String: Any]?
            let (sdk, manager) = try start(beforeSend: { cxRum in
                var edited = cxRum
                let session = cxRum[Keys.sessionContext.rawValue] as? [String: Any] ?? [:]
                seen = session
                edited[Keys.sessionContext.rawValue] = edit(session)
                return edited
            })
            let ended = try identity(of: manager)
            sdk.createNewSession()

            let session = try sessionContext(in: sdk)

            XCTAssertEqual(try prevIdentity(in: session), ended, name)
            XCTAssertNil(try XCTUnwrap(seen)[Wire.prevSession], "\(name): hidden, as session_id is")
            sdk.shutdown()
        }
    }

    func test_beforeSend_cannotInventOne() throws {
        let (sdk, _) = try start(beforeSend: { cxRum in
            var edited = cxRum
            var session = cxRum[Keys.sessionContext.rawValue] as? [String: Any] ?? [:]
            session[Wire.prevSession] = [Wire.sessionId: "forged"]
            edited[Keys.sessionContext.rawValue] = session
            return edited
        })

        let session = try sessionContext(of: makeSamplingSpan(eventType: .log), in: sdk)

        XCTAssertEqual(session[Wire.sessionId] as? String, "session_001")
        XCTAssertNil(session[Wire.prevSession])
    }

    // MARK: - One place only

    func test_itIsSentInsideSessionContextOnly_evenWhenBeforeSendAddsOne() throws {
        let (sdk, _) = try start(beforeSend: { $0.merging([Wire.prevSession: "forged"]) { _, new in new } })
        sdk.createNewSession()

        let cxRum = try cxRum(of: spanData(in: sdk), in: sdk)

        XCTAssertNil(cxRum[Wire.prevSession], "not at the cx_rum top level")
        XCTAssertNotNil((cxRum[Keys.sessionContext.rawValue] as? [String: Any])?[Wire.prevSession])
    }

    // MARK: - Helpers

    private func start(_ options: CoralogixExporterOptions = makeSamplingOptions(sampleRate: 100, exclude: []),
                       framework: SdkFramework = .swift,
                       beforeSend: (([String: Any]) -> [String: Any]?)? = nil) throws -> (CoralogixRum, SessionManager) {
        let manager = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
        var options = options
        options.beforeSend = beforeSend
        let sdk = CoralogixRum(options: options, sdkFramework: framework, sessionManager: manager)
        try XCTUnwrap(sdk.coralogixExporter).spanUploader = SamplingMockSpanUploader()
        sdk.crashDeliveryStore = .temporary()
        rum = sdk
        return (sdk, manager)
    }

    private func startSampledOut(exclude: Set<ExcludableInstrumentation>,
                                 beforeSendCallBack: (([[String: Any]]) -> Void)? = nil) throws -> (CoralogixRum, SessionManager) {
        var options = makeSamplingOptions(sampleRate: 0, exclude: exclude)
        options.beforeSendCallBack = beforeSendCallBack
        return try start(options, framework: beforeSendCallBack == nil ? .swift : .flutter(version: "test"))
    }

    private func startHeldForErrors() throws -> (CoralogixRum, SessionManager) {
        ErrorOnlyBuffer.testDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("PrevSession-\(UUID().uuidString)")
        addTeardownBlock {
            ErrorOnlyBuffer.testDirectory.map { try? FileManager.default.removeItem(at: $0) }
            ErrorOnlyBuffer.testDirectory = nil
        }
        return try start(makeErrorOnlyOptions(sampleRate: 0, alwaysTrack: true))
    }

    /// Session replay reports, over the bus, that it recorded `sessionId`.
    private func replayRecorded(_ sessionId: String) {
        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()
    }

    /// The live session was recorded.
    private func record(_ manager: SessionManager) {
        if let id = manager.currentSessionId { manager.markRecorded(id) }
    }

    private func errorSpan(in sdk: CoralogixRum) throws -> SpanData {
        try data(of: sdk.makeSpan(event: .error, source: .console, severity: .error))
    }

    private func export(_ span: SpanData, from sdk: CoralogixRum) {
        _ = sdk.coralogixExporter?.export(spans: [span], explicitTimeout: nil)
    }

    private func identity(of manager: SessionManager) throws -> Identity {
        identity(of: try XCTUnwrap(manager.sessionMetadata))
    }

    private func identity(of session: SessionMetadata) -> Identity {
        // The span carries whole seconds, as `session_creation_date` does.
        Identity(id: session.sessionId, creationMillis: Int(session.sessionCreationDate) * 1000)
    }

    /// Makes the live session older than an hour. Its identity is taken before the change is
    /// visible: from then on, any reader starts the next session.
    private func expireLiveSession(of manager: SessionManager) throws -> Identity {
        var live = try XCTUnwrap(manager.sessionMetadata)
        live.sessionCreationDate = Date().addingTimeInterval(-3601).timeIntervalSince1970
        manager.sessionMetadata = live
        return identity(of: live)
    }

    private func data(of span: any Span) throws -> SpanData {
        try XCTUnwrap(span as? any ReadableSpan).toSpanData()
    }

    private func spanData(ofEvent event: CoralogixEventType = .log, in sdk: CoralogixRum) throws -> SpanData {
        let span = sdk.makeSpan(event: event, source: .console, severity: .info)
        defer { span.end() }
        return try data(of: span)
    }

    private func cxRum(of span: SpanData, in sdk: CoralogixRum) throws -> [String: Any] {
        let event = try XCTUnwrap(sdk.coralogixExporter?.encodeSpans(spans: [span]).first)
        return try XCTUnwrap(CoralogixExporter.cxRum(of: event))
    }

    private func sessionContext(of span: SpanData, in sdk: CoralogixRum) throws -> [String: Any] {
        try XCTUnwrap(cxRum(of: span, in: sdk)[Keys.sessionContext.rawValue] as? [String: Any])
    }

    private func sessionContext(ofEvent event: CoralogixEventType = .log, in sdk: CoralogixRum) throws -> [String: Any] {
        try sessionContext(of: spanData(ofEvent: event, in: sdk), in: sdk)
    }

    private func sessionContext(ofCrash record: StoredCrashRecord, in sdk: CoralogixRum) throws -> [String: Any] {
        let span = sdk.makeSpan(event: .error, source: .crash, severity: .error, startsNewTrace: true)
        defer { span.end() }
        sdk.attribute(span, to: record)
        return try sessionContext(of: data(of: span), in: sdk)
    }

    /// The crash as the next launch sends it, once that launch has rotated and has a link of its own.
    private func relaunchedSessionContext(of crash: MappedCrash) throws -> [String: Any] {
        let (relaunch, _) = try start()
        relaunch.createNewSession()
        return try sessionContext(ofCrash: XCTUnwrap(relaunch.firstRecord(of: crash)), in: relaunch)
    }

    private func prevSession(in session: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(session[Wire.prevSession] as? [String: Any], "session_context.prev_session is missing")
    }

    private func prevIdentity(in session: [String: Any]) throws -> Identity {
        let prev = try prevSession(in: session)
        return Identity(id: try XCTUnwrap(prev[Wire.sessionId] as? String),
                        creationMillis: try XCTUnwrap(prev[Wire.creationDate] as? Int))
    }
}
