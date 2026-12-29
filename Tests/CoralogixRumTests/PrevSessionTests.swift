//
//  PrevSessionTests.swift
//  CoralogixRumTests
//
//  Every event of a session that followed another carries `session_context.prev_session`: the
//  session that just ended, in the browser SDK's shape.
//

import XCTest
import CrashReporter
import CoralogixInternal
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif
@testable import Coralogix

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
        savedCrashSession = CRXCrashContext.sections[Keys.crashContextSession.rawValue] as? [String: Any]
        // Takes the session an earlier test's shutdown left for the next init.
        _ = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
    }

    override func tearDown() {
        rum?.shutdown()
        rum = nil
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
        let (sdk, _) = try start()
        // A manager of its own: `sdk` may follow an instance an earlier test shut down.
        let first = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
        let stamped = Dictionary(uniqueKeysWithValues: first.sessionSpanAttributes().map { ($0.key, AttributeValue.string($0.value)) })

        let session = try sessionContext(of: makeSamplingSpan(eventType: .log, extraAttributes: stamped), in: sdk)

        XCTAssertEqual(session[Wire.sessionId] as? String, first.currentSessionId)
        XCTAssertNil(session[Wire.prevSession])
    }

    // MARK: - Sessions that started while the user was away

    /// Events are dropped while the user is away, so a session that starts then is never seen.
    func test_aSessionStartedWhileIdle_isPassedOver_whenTheUserReturns() throws {
        let (sdk, manager) = try start()
        manager.hasRecording = true
        let seen = try passAnHourAway(manager)
        let unseen = try identity(of: manager)
        XCTAssertNotEqual(unseen.id, seen.id, "the hour limit must have started a session")

        manager.updateActivityTime()

        let session = try sessionContext(in: sdk)
        XCTAssertNotEqual(session[Wire.sessionId] as? String, unseen.id)
        XCTAssertEqual(try prevIdentity(in: session), seen)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
    }

    func test_severalSessionsStartedWhileIdle_areAllPassedOver() throws {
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

    func test_shutdownWhileAway_handsOverTheLastSeenSession() throws {
        let (sdk, manager) = try start()
        let seen = try passAnHourAway(manager)
        sdk.shutdown()

        let (again, _) = try start()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: again)), seen)
    }

    /// The user is away, and work in the background reads the session after its hour is over.
    /// Returns the session that ended.
    @discardableResult
    private func passAnHourAway(_ manager: SessionManager) throws -> Identity {
        manager.lastActivity = Date().addingTimeInterval(-(2 * 60 * 60))
        let ended = try expireLiveSession(of: manager)
        XCTAssertNotEqual(manager.getSessionMetadata()?.sessionId, ended.id)
        return ended
    }

    // MARK: - Shutdown and init again

    func test_initAfterShutdown_carriesTheSessionLiveAtShutdown() throws {
        let (sdk, manager) = try start()
        let ended = try identity(of: manager)
        sdk.shutdown()

        let (again, _) = try start()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: again)), ended)
    }

    /// The stopped manager keeps observing activity and can still rotate; those sessions sent nothing.
    func test_aRotationAfterShutdown_doesNotReplaceTheSessionLiveAtShutdown() throws {
        let (sdk, manager) = try start()
        let ended = try identity(of: manager)
        sdk.shutdown()
        manager.setupSessionMetadata()

        let (again, _) = try start()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: again)), ended)
    }

    func test_onlyTheFirstInitAfterAShutdown_carriesIt() throws {
        let (sdk, manager) = try start()
        let ended = try identity(of: manager)
        sdk.shutdown()

        let next = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
        let later = SessionManager(snapshotStore: SessionSnapshotStore.temporary())

        XCTAssertEqual(next.lastPublishedCrashStamp?.prevSession?.id, ended.id)
        XCTAssertNotNil(later.lastPublishedCrashStamp)
        XCTAssertNil(later.lastPublishedCrashStamp?.prevSession, "it was already named by the first one")
    }

    // MARK: - Recording flags

    func test_aRecordedSession_isMarkedRecorded_inTheNextOne() throws {
        let (sdk, manager) = try start()
        manager.hasRecording = true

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
        manager.hasRecording = true

        let prev = try prevSession(in: sessionContext(in: sdk))
        XCTAssertEqual(prev[Wire.hasRecording] as? Bool, false, "the live session's recording is not the ended one's")
        XCTAssertEqual(prev[Wire.hasScreenshot] as? Bool, false)
        XCTAssertEqual(Set(prev.keys), [Wire.sessionId, Wire.creationDate, Wire.hasRecording, Wire.hasScreenshot])
    }

    /// The first upload of a session can end after the session did.
    func test_anUploadThatEndsAfterTheRotation_marksTheSessionItRecorded_notTheLiveOne() throws {
        let (sdk, manager) = try start()
        let recorded = try identity(of: manager)
        sdk.createNewSession()

        sdk.sessionWasRecorded(recorded.id)

        let session = try sessionContext(in: sdk)
        XCTAssertEqual(try prevIdentity(in: session), recorded)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
        XCTAssertEqual(session[Wire.hasRecording] as? Bool, false, "nothing of the live session was recorded")
        XCTAssertEqual(manager.lastPublishedCrashStamp?.prevSession?.hasRecording, true,
                       "a crash now must carry it too")
    }

    func test_anUploadThatEndsBetweenShutdownAndInit_marksTheSessionItRecorded() throws {
        let (sdk, manager) = try start()
        let ended = try identity(of: manager)
        sdk.shutdown()

        sdk.sessionWasRecorded(ended.id)

        let session = try sessionContext(in: start().0)
        XCTAssertEqual(try prevIdentity(in: session), ended)
        XCTAssertEqual(try prevSession(in: session)[Wire.hasRecording] as? Bool, true)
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

    /// With any type excluded from sampling, the session's own init is sent too.
    func test_aSampledOutSessionThatStillReports_isNamed() throws {
        let (sdk, manager) = try start(makeSamplingOptions(sampleRate: 100, exclude: [.errors]))
        sdk.createNewSession()
        manager.setSessionSampledIn(false)
        let reporting = try identity(of: manager)

        sdk.createNewSession()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: sdk)), reporting)
    }

    func test_shutdownInASampledOutSession_handsOverTheLastSentOne() throws {
        let (sdk, manager) = try start()
        let sent = try identity(of: manager)
        sdk.createNewSession()
        manager.setSessionSampledIn(false)
        sdk.shutdown()

        let (again, _) = try start()

        XCTAssertEqual(try prevIdentity(in: sessionContext(in: again)), sent)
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

    /// Session replay outlives a shutdown, so a new init has to tell it which session it records now.
    func test_initAfterShutdown_movesSessionReplayToTheNewSession() throws {
        let savedReplay = SdkManager.shared.getSessionReplay()
        defer { SdkManager.shared.register(sessionReplayInterface: savedReplay) }
        let (sdk, _) = try start()
        let replay = MockSessionReplay()
        SdkManager.shared.register(sessionReplayInterface: replay)
        sdk.shutdown()

        let (second, manager) = try start()

        XCTAssertEqual(replay.sessionIds.last, try identity(of: manager).id)
        XCTAssertFalse(second.getPublicKey().isEmpty)
        XCTAssertEqual(replay.publicKeys.last, second.getPublicKey(), "replay reads the key back when its session changes")
    }

    /// A stopped instance can still start a session of its own, when the user returns for example.
    func test_aStoppedInstance_doesNotTakeSessionReplayFromTheNewOne() throws {
        let savedReplay = SdkManager.shared.getSessionReplay()
        defer { SdkManager.shared.register(sessionReplayInterface: savedReplay) }
        let (stopped, stoppedManager) = try start()
        let replay = MockSessionReplay()
        SdkManager.shared.register(sessionReplayInterface: replay)
        stopped.shutdown()
        let (_, manager) = try start()

        stoppedManager.setupSessionMetadata()

        XCTAssertEqual(replay.sessionIds.last, try identity(of: manager).id)
    }

    func test_anUploadOfTheLiveSession_marksIt() throws {
        let (sdk, manager) = try start()

        sdk.sessionWasRecorded(try identity(of: manager).id)

        XCTAssertEqual(try sessionContext(in: sdk)[Wire.hasRecording] as? Bool, true)
    }

    /// A second rotation before the first one's callbacks ran must not hand A's recording to B.
    func test_aRotationInsideARotationsCallback_doesNotInheritTheRecording() throws {
        let manager = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
        manager.hasRecording = true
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
        manager.hasRecording = true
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
        manager.hasRecording = true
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
                       beforeSend: (([String: Any]) -> [String: Any]?)? = nil) throws -> (CoralogixRum, SessionManager) {
        let manager = SessionManager(snapshotStore: SessionSnapshotStore.temporary())
        var options = options
        options.beforeSend = beforeSend
        let sdk = CoralogixRum(options: options, sessionManager: manager)
        try XCTUnwrap(sdk.coralogixExporter).spanUploader = SamplingMockSpanUploader()
        sdk.crashDeliveryStore = .temporary()
        rum = sdk
        return (sdk, manager)
    }

    private func startHeldForErrors() throws -> (CoralogixRum, SessionManager) {
        ErrorOnlyBuffer.testDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("PrevSession-\(UUID().uuidString)")
        addTeardownBlock {
            ErrorOnlyBuffer.testDirectory.map { try? FileManager.default.removeItem(at: $0) }
            ErrorOnlyBuffer.testDirectory = nil
        }
        return try start(makeErrorOnlyOptions(sampleRate: 0, alwaysTrack: true))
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
