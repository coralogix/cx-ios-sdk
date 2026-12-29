//
//  CxRumBuilderTests.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 11/09/2025.
//

import XCTest
import CoralogixInternal
@testable import Coralogix

class MockSessionManager: SessionManager {
    var lastSnapshotTime: Date?
    var errorCount = 0
    var clickCount = 0
    var hasRec = false
    
    var incrementErrorCounterCallCount = 0
    var decrementErrorCounterCallCount = 0

    // Records of its own by default, so a record persisted by one test never surfaces
    // as another test's previous-launch record.
    convenience init() {
        self.init(snapshotStore: SessionSnapshotStore.temporary())
    }

    override func getErrorCount() -> Int { return errorCount }
    override var lastSnapshotEventTime: Date? {
        get { return lastSnapshotTime }
        set { lastSnapshotTime = newValue }
    }

    override func incrementErrorCounter() {
        incrementErrorCounterCallCount += 1
        errorCount += 1
    }

    override func decrementErrorCounter() {
        decrementErrorCounterCallCount += 1
        if errorCount > 0 { errorCount -= 1 }
    }
}

class MockViewManager: ViewManager {
    var uniqueViewCount = 0
    override func getUniqueViewCount() -> Int {
        return uniqueViewCount
    }
}

class CxRumBuilderTests: XCTestCase {
    
    var sut: CxRumBuilder! // System Under Test
    var mockSessionManager: MockSessionManager!
    var mockViewManager: MockViewManager!
    var mockOtel: MockSpanData!
    var mockVersionMetadata: VersionMetadata!
    var mockViewerManager: ViewManager!
    var mockNetworkManager: NetworkManager!
    var options: CoralogixExporterOptions?
    var mockSpanData: SpanDataProtocol!
    
    let statTime = Date()
    let endTime = Date()
    
    // This method is called before each test
    override func setUp() {
        super.setUp()
        
        mockSessionManager = MockSessionManager()
        // Align the active session with the session stamped on the mock spans: tokens
        // armed via triggerSnapshotOnNextEvent carry the active session's id, and build()
        // rejects tokens whose session doesn't match the carrier span's. The creation
        // date must be recent — arming routes through getSessionMetadata(), which
        // rotates (and re-stamps) a session older than an hour.
        mockSessionManager.sessionMetadata = SessionMetadata(sessionId: "session_001",
                                                             sessionCreationDate: Date().timeIntervalSince1970,
                                                             using: MockKeyChain())
        mockNetworkManager = NetworkManager()
        
        mockViewManager = MockViewManager(keyChain: KeychainManager())
        mockVersionMetadata = VersionMetadata(appName: "ExampleApp", appVersion: "1.1.1")
        
        mockSpanData = MockSpanData(attributes: [
            Keys.eventType.rawValue: AttributeValue("error"),
            Keys.source.rawValue: AttributeValue("userAction"),
            Keys.severity.rawValue: AttributeValue("5"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)
        ])
    }
    
    // This method is called after each test
    override func tearDown() {
        sut = nil
        mockOtel = nil
        mockSpanData = nil
        mockSessionManager = nil
        mockViewManager = nil
        super.tearDown()
    }
    
    // MARK: - Test Cases
    
    func test_build_whenIsError_createsSnapshotAndIncrementsCounter() {
        // GIVEN: An error event
        let eventContext = makeEventContext(severity: 5, type: "log")
        guard let sut = makeSUT() else { return XCTFail("Failed to instantiate CxRumBuilder") }
        
        // WHEN: We build the snapshot context
        let snapshotContext = sut.buildSnapshotContextIfNeeded(for: eventContext)
        
        // THEN: A snapshot should be created and the counter incremented
        XCTAssertNotNil(snapshotContext, "Snapshot context should be created for an error event.")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 1, "Error counter should be incremented.")
        XCTAssertNotNil(mockSessionManager.lastSnapshotTime, "Snapshot time should be updated.")
    }
    
    func test_build_whenIsNavigation_createsSnapshotWithoutIncrementingCounter() {
        // GIVEN: A navigation event
        let eventContext = makeEventContext(severity: 3, type: "navigation")
        guard let sut = makeSUT() else { return XCTFail("Failed to instantiate CxRumBuilder") }
        
        // WHEN: We build the snapshot context
        let snapshotContext = sut.buildSnapshotContextIfNeeded(for: eventContext)
        
        // THEN: A snapshot should be created but the error counter should NOT be incremented
        XCTAssertNotNil(snapshotContext, "Snapshot context should be created for a navigation event.")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0, "Error counter should NOT be incremented.")
        XCTAssertNotNil(mockSessionManager.lastSnapshotTime, "Snapshot time should be updated.")
    }
    
    func test_build_whenNoConditionsMet_returnsNil() {
        // GIVEN: A normal event and a recent snapshot
        mockSessionManager.lastSnapshotTime = Date().addingTimeInterval(-30)
        let eventContext = makeEventContext(severity: 3, type: "log")
        guard let sut = makeSUT(currentTime: Date()) else { return XCTFail("Failed to instantiate CxRumBuilder") }
        let initialSnapshotTime = mockSessionManager.lastSnapshotTime
        
        // WHEN: We build the snapshot context
        let snapshotContext = sut.buildSnapshotContextIfNeeded(for: eventContext)
        
        // THEN: No snapshot should be created
        XCTAssertNil(snapshotContext, "Snapshot context should be nil when no conditions are met.")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0, "Error counter should NOT be incremented.")
        XCTAssertEqual(mockSessionManager.lastSnapshotTime, initialSnapshotTime, "Snapshot time should NOT be updated.")
    }
    
    func test_build_whenOneMinuteHasPassed_createsSnapshot() {
        // GIVEN: The last snapshot was over a minute ago, controlled precisely
        let now = Date()
        let eventContext = makeEventContext(severity: 3, type: "log")
        guard let sut = makeSUT(currentTime: now) else { return XCTFail("Failed to instantiate CxRumBuilder") }

        mockSessionManager.lastSnapshotTime = now.addingTimeInterval(-61)

        // WHEN: We build the snapshot context
        let snapshotContext = sut.buildSnapshotContextIfNeeded(for: eventContext)

        // THEN: A snapshot should be created
        XCTAssertNotNil(snapshotContext, "Snapshot context should be created when one minute has passed.")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0, "Error counter should NOT be incremented.")
        XCTAssertNotNil(mockSessionManager.lastSnapshotTime, "Snapshot time should be updated.")
    }

    func test_build_whenLastSnapshotEventTimeIsNil_createsSnapshotForGenericEvent() {
        // GIVEN: No snapshot has been emitted yet (initial launch or just-rotated session)
        //        and a non-error/non-navigation event arrives.
        mockSessionManager.lastSnapshotTime = nil
        let eventContext = makeEventContext(severity: 3, type: "log")
        guard let sut = makeSUT() else { return XCTFail("Failed to instantiate CxRumBuilder") }

        // WHEN: We build the snapshot context
        let snapshotContext = sut.buildSnapshotContextIfNeeded(for: eventContext)

        // THEN: A snapshot should be created — nil means "throttle expired" so the
        // fresh session gets its first snapshot on the first qualifying event,
        // matching the intent documented in SessionManager.setupSessionMetadata().
        XCTAssertNotNil(snapshotContext, "Snapshot should be created when lastSnapshotEventTime is nil (fresh session).")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0, "Error counter should NOT be incremented for a log event.")
        XCTAssertNotNil(mockSessionManager.lastSnapshotTime, "Snapshot time should be updated after emission.")
    }


    // MARK: - setUserContext snapshot promotion (pending trigger consumed at build)

    func test_buildSnapshotContext_pendingTrigger_promotesPlainEvent() {
        // GIVEN: A plain event (non-error, non-navigation) with the throttle active,
        // so only the user-context promotion can produce a snapshot.
        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        let eventContext = makeEventContext(severity: 3, type: "log")
        guard let sut = makeSUT(currentTime: now) else { return XCTFail("Failed to instantiate CxRumBuilder") }

        XCTAssertNil(sut.buildSnapshotContextIfNeeded(for: eventContext, pendingTrigger: nil),
                     "A plain event with an active throttle must not emit a snapshot")

        mockSessionManager.errorCount = 3
        mockSessionManager.incrementClickCounter()
        mockSessionManager.incrementClickCounter()
        mockViewManager.uniqueViewCount = 5

        let promoted = sut.buildSnapshotContextIfNeeded(for: eventContext, pendingTrigger: PendingSnapshotTrigger())
        XCTAssertNotNil(promoted, "A user-context change must promote the same plain event to a snapshot")
        XCTAssertEqual(promoted?.errorCount, 3, "Promoted snapshot must carry the current error count")
        XCTAssertEqual(promoted?.actionCount, 2, "Promoted snapshot must carry the current click count")
        XCTAssertEqual(promoted?.viewCount, 5, "Promoted snapshot must carry the current unique-view count")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0,
                       "Promotion of a non-error event must not touch the error counter")
    }

    func test_build_armedTrigger_promotesAndConsumesExactlyOnce() {
        // Arm first: only a span that starts at/after the arm may carry the promotion.
        mockSessionManager.triggerSnapshotOnNextEvent()

        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        guard let sut = makeSUT(currentTime: now, eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        let promoted = sut.build()
        XCTAssertNotNil(promoted?.snapshotContext,
                        "An armed trigger must promote the next built event to a snapshot")
        XCTAssertNotNil(promoted?.consumedSnapshotTrigger,
                        "The built event must record the token it consumed")

        // One-shot: with the throttle re-activated, the next build yields no snapshot.
        mockSessionManager.lastSnapshotTime = now
        let following = sut.build()
        XCTAssertNil(following?.snapshotContext,
                     "The trigger is one-shot — the event after the promoted one must not emit a snapshot")
        XCTAssertNil(following?.consumedSnapshotTrigger)
    }

    func test_build_errorEvent_alsoConsumesPendingTrigger() {
        // Browser parity: any emitted snapshot satisfies the pending request. The
        // consume is unconditional in build(), so an error-driven snapshot clears
        // the flag and no second, spurious promotion follows.
        mockSessionManager.triggerSnapshotOnNextEvent()

        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        guard let errorSut = makeSUT(currentTime: now, eventType: "error") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        let errorRum = errorSut.build()
        XCTAssertNotNil(errorRum?.snapshotContext, "The error event emits a snapshot via its own trigger")
        XCTAssertNotNil(errorRum?.consumedSnapshotTrigger,
                        "The error-driven snapshot must also consume the pending trigger")

        mockSessionManager.lastSnapshotTime = now
        guard let plainSut = makeSUT(currentTime: now, eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }
        XCTAssertNil(plainSut.build()?.snapshotContext,
                     "No second promotion after the error-driven snapshot consumed the trigger")
    }

    func test_build_promotedEvent_carriesArmTimeUserContext() {
        // The carrier span's attributes and the options copy both hold the OLD user
        // ("12345" / John Doe) — only the token knows the context that armed it. The
        // promoted event must report the token's identity, not the span-stamped one.
        let newUser = UserContext(userId: "user-after-login",
                                  userName: "New Name",
                                  userEmail: "new@example.com",
                                  userMetadata: ["plan": "pro"])
        mockSessionManager.triggerSnapshotOnNextEvent(userContext: newUser)

        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        guard let sut = makeSUT(currentTime: now, eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        guard let promoted = sut.build() else { return XCTFail("build() returned nil") }
        XCTAssertNotNil(promoted.snapshotContext, "The armed token must promote the event")
        XCTAssertEqual(promoted.sessionContext?.userId, "user-after-login")
        XCTAssertEqual(promoted.sessionContext?.userName, "New Name")
        XCTAssertEqual(promoted.sessionContext?.userEmail, "new@example.com")
        XCTAssertEqual(promoted.sessionContext?.userMetadata, ["plan": "pro"])
    }

    func test_build_sessionContext_reflectsAccountFromCurrentUserContext() {
        // setUserContext replaces options.userContext; the exporter hands the current
        // options to the builder per span, so the new account lands on session_context.
        guard makeSUT() != nil, var updated = options else { return XCTFail("Failed to instantiate CxRumBuilder") }
        updated.userContext = UserContext(userId: "12345", userName: "John Doe", userEmail: "john.doe@example.com",
                                          userMetadata: [:], accountId: "0101", accountName: "stas da vince")
        let sut = CxRumBuilder(otel: mockOtel,
                               versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                               sessionManager: mockSessionManager,
                               viewManager: mockViewManager,
                               networkManager: NetworkManager(),
                               options: updated)

        let sessionContext = sut.build()?.sessionContext?.getDictionary()

        XCTAssertEqual(sessionContext?[Keys.accountId.rawValue] as? String, "0101")
        XCTAssertEqual(sessionContext?[Keys.accountName.rawValue] as? String, "stas da vince")
    }

    func test_build_promotedEvent_clearedContext_reportsEmptyIdentity() {
        // setUserContext(nil) arms the token with a nil context — the promoted event
        // must report the cleared identity, not the span-stamped old user, and must
        // omit user_metadata just like every non-promoted event after the clear
        // (a synthetic empty dict would put "user_metadata": {} on this one event).
        mockSessionManager.triggerSnapshotOnNextEvent(userContext: nil)

        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        guard let sut = makeSUT(currentTime: now, eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        guard let promoted = sut.build() else { return XCTFail("build() returned nil") }
        XCTAssertNotNil(promoted.snapshotContext)
        XCTAssertEqual(promoted.sessionContext?.userId, "")
        XCTAssertEqual(promoted.sessionContext?.userName, "")
        XCTAssertEqual(promoted.sessionContext?.userEmail, "")
        XCTAssertNil(promoted.sessionContext?.userMetadata,
                     "A cleared context carries no metadata — nil keeps user_metadata off the wire")
    }

    func test_build_spanCreatedBeforeArm_isNotPromotedAndHandsTokenBack() {
        // A buffered span created before setUserContext describes a moment before the
        // user change — promoting it would rewrite that moment's identity and disagree
        // with what tracesExporter already emitted for the same span. The token must
        // survive for the next post-arm event instead.
        let spanTime = Date().addingTimeInterval(-10)
        mockSessionManager.lastSnapshotTime = spanTime
        guard let sut = makeSUT(currentTime: spanTime, eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        mockSessionManager.triggerSnapshotOnNextEvent(
            userContext: UserContext(userId: "user-after-login", userName: "New Name",
                                     userEmail: "new@example.com", userMetadata: [:]))

        guard let rum = sut.build() else { return XCTFail("build() returned nil") }
        XCTAssertNil(rum.snapshotContext, "A span that started before the arm must not carry the promotion")
        XCTAssertEqual(rum.sessionContext?.userId, "12345",
                       "The pre-arm span must keep the identity stamped at its creation")
        XCTAssertNotNil(mockSessionManager.consumePendingSnapshotTrigger(),
                        "The rejected token must be handed back for the next post-arm event")
    }

    func test_build_naturalSnapshot_keepsSpanStampedIdentity() {
        // A snapshot emitted by the throttle (no token) must not have its identity
        // touched — the override applies only to token-promoted events.
        mockSessionManager.lastSnapshotTime = nil
        guard let sut = makeSUT(currentTime: Date(), eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        guard let natural = sut.build() else { return XCTFail("build() returned nil") }
        XCTAssertNotNil(natural.snapshotContext, "nil throttle must emit a natural snapshot")
        XCTAssertEqual(natural.sessionContext?.userId, "12345",
                       "A natural snapshot keeps the span-stamped identity")
        XCTAssertEqual(natural.sessionContext?.userName, "John Doe")
    }

    func test_build_tokenFromAnotherSession_isRejectedAndHandedBack() {
        // A buffered span from a rotated-out session exports after the arm: it must not
        // be promoted with the new session's identity, and must not burn the token
        // meant for the new session's own events.
        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        guard let sut = makeSUT(currentTime: now, eventType: "log") else { return XCTFail("Failed to instantiate CxRumBuilder") }

        // The active session moves past the span's stamped "session_001" before arming.
        mockSessionManager.sessionMetadata = SessionMetadata(sessionId: "session-B",
                                                             sessionCreationDate: now.timeIntervalSince1970,
                                                             using: MockKeyChain())
        mockSessionManager.triggerSnapshotOnNextEvent(
            userContext: UserContext(userId: "user-B", userName: "B", userEmail: "b@example.com", userMetadata: [:]))

        guard let rum = sut.build() else { return XCTFail("build() returned nil") }
        XCTAssertNil(rum.snapshotContext, "A span from another session must not be promoted by the token")
        XCTAssertEqual(rum.sessionContext?.userId, "12345",
                       "The rotated-out session's span must keep its own stamped identity")
        XCTAssertNotNil(mockSessionManager.consumePendingSnapshotTrigger(),
                        "The rejected token must be handed back for the armed session's own events")
    }

    func test_build_droppedSpan_missingSessionAttributes_keepsTriggerArmed() {
        // A span dropped by the session-attributes guard never exports, so it must
        // not swallow the one-shot promotion — the next accepted event still carries it.
        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        guard let sut = makeNoSessionSUT(currentTime: now) else { return XCTFail("Failed to instantiate CxRumBuilder") }

        mockSessionManager.triggerSnapshotOnNextEvent()

        XCTAssertNil(sut.build(), "A span without session attributes must be dropped")
        XCTAssertNotNil(mockSessionManager.consumePendingSnapshotTrigger(),
                        "The dropped span must leave the pending trigger armed for the next accepted event")
    }

    func test_payload_afterArmingTrigger_emitsIsSnapshotEventAndSnapshotContext() throws {
        // Throttle active — only the armed trigger can promote this plain event.
        mockSessionManager.triggerSnapshotOnNextEvent()

        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        mockSessionManager.errorCount = 2
        mockSessionManager.hasRecording = true
        mockViewManager.uniqueViewCount = 4

        guard let cxRum = makeSUT(currentTime: now, eventType: "log")?.build() else {
            return XCTFail("build() returned nil")
        }
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager)
        let payload = builder.build()

        XCTAssertEqual(payload[Keys.isSnapshotEvent.rawValue] as? Bool, true,
                       "The promoted event must be flagged as a snapshot event on the wire")
        let snapshot = try XCTUnwrap(payload[Keys.snapshotContext.rawValue] as? [String: Any],
                                     "The promoted event must carry a snapshot_context dictionary")
        XCTAssertEqual(snapshot[Keys.errorCount.rawValue] as? Int, 2)
        XCTAssertEqual(snapshot[Keys.viewCount.rawValue] as? Int, 4)
        XCTAssertEqual(snapshot[Keys.hasRecording.rawValue] as? Bool, true)
        let timestamp = try XCTUnwrap(snapshot[Keys.timestamp.rawValue] as? Int, "snapshot_context must carry a millisecond timestamp")
        XCTAssertGreaterThan(timestamp, 0)
    }

    // MARK: - Background life-cycle event always carries a snapshot

    private func makeLifeCycleSUT(_ lifeCycleType: Keys, currentTime: Date) -> CxRumBuilder? {
        makeSUT(currentTime: currentTime,
                eventType: CoralogixEventType.lifeCycle.rawValue,
                extraAttributes: [Keys.type.rawValue: AttributeValue(lifeCycleType.rawValue)])
    }

    func test_build_backgroundEvent_insideThrottleWindow_carriesSnapshotWithLiveCounts() throws {
        let now = Date()
        let throttleStart = now.addingTimeInterval(-5)
        mockSessionManager.lastSnapshotTime = throttleStart
        mockSessionManager.errorCount = 2
        mockSessionManager.incrementClickCounter()
        mockViewManager.uniqueViewCount = 3

        let rum = try XCTUnwrap(makeLifeCycleSUT(.appDidEnterBackgroundNotification, currentTime: now)?.build())

        let snapshot = try XCTUnwrap(rum.snapshotContext,
                                     "The background event must carry a snapshot even inside the one-minute window")
        XCTAssertEqual(snapshot.errorCount, 2)
        XCTAssertEqual(snapshot.actionCount, 1)
        XCTAssertEqual(snapshot.viewCount, 3)
        let stamped = try XCTUnwrap(mockSessionManager.lastSnapshotTime)
        XCTAssertGreaterThan(stamped, throttleStart, "The forced snapshot restarts the throttle window")
    }

    func test_build_otherLifeCycleEvents_insideThrottleWindow_carryNoSnapshot() throws {
        let others: [Keys] = [.appDidFinishLaunching,
                              .appDidBecomeActiveNotification,
                              .appWillTerminateNotification,
                              .appDidReceiveMemoryWarningNotification]
        for lifeCycleType in others {
            let now = Date()
            mockSessionManager.lastSnapshotTime = now
            let rum = try XCTUnwrap(makeLifeCycleSUT(lifeCycleType, currentTime: now)?.build())
            XCTAssertNil(rum.snapshotContext, "\(lifeCycleType.rawValue) must keep the normal throttle")
        }
    }

    func test_build_backgroundEvent_doesNotCountAnError() throws {
        let now = Date()
        mockSessionManager.lastSnapshotTime = now
        mockSessionManager.errorCount = 4

        let rum = try XCTUnwrap(makeLifeCycleSUT(.appDidEnterBackgroundNotification, currentTime: now)?.build())

        XCTAssertEqual(rum.snapshotContext?.errorCount, 4)
        XCTAssertEqual(mockSessionManager.errorCount, 4)
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0)
    }

    func test_build_backgroundEvent_consumesPendingUserContextTokenOnce() throws {
        let newUser = UserContext(userId: "user-after-login", userName: "New Name",
                                  userEmail: "new@example.com", userMetadata: [:])
        mockSessionManager.triggerSnapshotOnNextEvent(userContext: newUser)
        let now = Date()
        mockSessionManager.lastSnapshotTime = now

        let rum = try XCTUnwrap(makeLifeCycleSUT(.appDidEnterBackgroundNotification, currentTime: now)?.build())

        XCTAssertNotNil(rum.snapshotContext)
        XCTAssertNotNil(rum.consumedSnapshotTrigger,
                        "The background event must record the token so a beforeSend drop hands it back")
        XCTAssertEqual(rum.sessionContext?.userId, "user-after-login")
        XCTAssertNil(mockSessionManager.consumePendingSnapshotTrigger(), "The token is one-shot")
    }

    func test_build_backgroundEventOfRetiredSession_getsNoForcedSnapshot() throws {
        mockSessionManager = makeSessionManager(liveSessionId: "session_001")
        mockSessionManager.snapshotStore.persist(SessionSnapshotRecord(sessionId: "rotated-out-session", errorCount: 1,
                                                                       viewCount: 1, actionCount: 1, hasRecording: false))
        let liveSnapshotTime = Date()
        mockSessionManager.lastSnapshotTime = liveSnapshotTime

        let rum = try XCTUnwrap(build(makeSpan(sessionId: "rotated-out-session",
                                               severity: .info,
                                               eventType: CoralogixEventType.lifeCycle.rawValue,
                                               extraAttributes: [
                                                Keys.type.rawValue: AttributeValue(Keys.appDidEnterBackgroundNotification.rawValue)
                                               ])))

        XCTAssertNil(rum.snapshotContext, "A retired session's background event must not borrow live counts")
        XCTAssertEqual(mockSessionManager.lastSnapshotTime, liveSnapshotTime,
                       "Another session's span must not restart the live throttle")
    }

    /// A span with no session attributes — build() drops it at the SessionContext guard.
    private func makeNoSessionSUT(currentTime: Date) -> CxRumBuilder? {
        let otel = MockSpanData(attributes: [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue("log"),
            Keys.source.rawValue: AttributeValue("console")
        ], startTime: currentTime, endTime: currentTime, spanId: "20", traceId: "30", name: "testSpan", kind: 1)

        let options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                               userContext: nil,
                                               environment: "PROD",
                                               application: "TestApp-iOS",
                                               version: "1.0",
                                               publicKey: "token",
                                               debug: true)
        return CxRumBuilder(otel: otel,
                            versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                            sessionManager: mockSessionManager,
                            viewManager: mockViewManager,
                            networkManager: NetworkManager(),
                            options: options)
    }

    private func makeSUT(currentTime: Date = Date()) -> CxRumBuilder? {
        // This helper creates the System Under Test with a controlled start time
        let endTime = Date()
        self.mockOtel =  MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                                   Keys.eventType.rawValue: AttributeValue("log"),
                                                   Keys.source.rawValue: AttributeValue("console"),
                                                   Keys.environment.rawValue: AttributeValue("prod"),
                                                   Keys.userId.rawValue: AttributeValue("12345"),
                                                   Keys.userName.rawValue: AttributeValue("John Doe"),
                                                   Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                                   Keys.sessionId.rawValue: AttributeValue("session_001"),
                                                   Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)],
                                      startTime: currentTime,
                                      endTime: endTime,
                                      spanId: "20",
                                      traceId: "30",
                                      name: "testSpan",
                                      kind: 1,
                                      statusCode: ["status": "ok"],
                                      resources: ["a": AttributeValue("1"),
                                                  "b": AttributeValue("2"),
                                                  "c": AttributeValue("3")])
        
        let userContext = UserContext(userId: "12345",
                                      userName: "John Doe",
                                      userEmail: "john.doe@example.com",
                                      userMetadata: ["userId": "12345"])
        
        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: userContext,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                          ignoreUrls: [], //[".*\\.il$", "https://www.coralogix.com/academy"],
                                          ignoreErrors: [], //[".*errorcode=.*", "Im cusom Error"],
                                          labels: ["key": "value"],
                                          debug: true)
        
        guard let options = options else { return nil }
        
        return CxRumBuilder(
            otel: mockOtel,
            versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
            sessionManager: mockSessionManager,
            viewManager: mockViewManager,
            networkManager: NetworkManager(), // Can also be mocked if needed
            options: options
        )
    }
    
    
    private func makeEventContext(severity: Int, type: String) -> EventContext {
        let mockSpanData = MockSpanData(attributes: [
            Keys.severity.rawValue: AttributeValue("\(severity)"),
            Keys.eventType.rawValue: AttributeValue(type)
        ])
        return EventContext(otel: mockSpanData)
    }

    // MARK: - CX-44687: isNavigationEvent + viewNumber wire emission

    func test_build_isNavigationEvent_trueForNavigationType() {
        guard let cxRum = makeSUT(currentTime: Date(), eventType: "navigation")?.build() else {
            return XCTFail("build() returned nil for navigation event")
        }
        XCTAssertTrue(cxRum.isNavigationEvent)
    }

    func test_build_isNavigationEvent_falseForLog() {
        guard let cxRum = makeSUT(currentTime: Date(), eventType: "log")?.build() else {
            return XCTFail("build() returned nil for log event")
        }
        XCTAssertFalse(cxRum.isNavigationEvent)
    }

    func test_build_isNavigationEvent_falseForError() {
        guard let cxRum = makeSUT(currentTime: Date(), eventType: "error")?.build() else {
            return XCTFail("build() returned nil for error event")
        }
        XCTAssertFalse(cxRum.isNavigationEvent)
    }

    func test_build_isNavigationEvent_falseForNetworkRequest() {
        guard let cxRum = makeSUT(currentTime: Date(), eventType: "network-request")?.build() else {
            return XCTFail("build() returned nil for network-request event")
        }
        XCTAssertFalse(cxRum.isNavigationEvent)
    }

    func test_build_viewNumber_nilBeforeAnyView() {
        // ViewManager fresh — no view has been set.
        mockViewManager = MockViewManager(keyChain: MockKeyChain())
        guard let cxRum = makeSUT(currentTime: Date(), eventType: "log")?.build() else {
            return XCTFail("build() returned nil")
        }
        XCTAssertNil(cxRum.viewNumber,
                     "events fired before any view appears must omit view_number")
    }

    func test_build_viewNumber_propagatesFromViewManager() {
        // Drive ViewManager through 3 distinct appearances → expect view_number = 2.
        mockViewManager = MockViewManager(keyChain: MockKeyChain())
        mockViewManager.set(cxView: CXView(state: .notifyOnAppear, name: "A"))
        mockViewManager.set(cxView: CXView(state: .notifyOnAppear, name: "B"))
        mockViewManager.set(cxView: CXView(state: .notifyOnAppear, name: "C"))

        guard let cxRum = makeSUT(currentTime: Date(), eventType: "log")?.build() else {
            return XCTFail("build() returned nil")
        }
        XCTAssertEqual(cxRum.viewNumber, 2)
    }

    func test_payload_emitsIsNavigationEventAtTopLevel() {
        guard let cxRum = makeSUT(currentTime: Date(), eventType: "log")?.build() else {
            return XCTFail("build() returned nil")
        }
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager)
        let payload = builder.build()

        // Must appear at cx_rum top level, NOT inside view_context / event_context.
        XCTAssertNotNil(payload[Keys.isNavigationEvent.rawValue],
                        "isNavigationEvent must be emitted at the cx_rum top level on every event")
        XCTAssertEqual(payload[Keys.isNavigationEvent.rawValue] as? Bool, false)

        // Confirm it's NOT nested under event_context.
        let ec = payload[Keys.eventContext.rawValue] as? [String: Any]
        XCTAssertNil(ec?[Keys.isNavigationEvent.rawValue],
                     "isNavigationEvent must not be nested under event_context")
    }

    // Pins the literal wire values: tvOS reports `platform: tv` and carries the SDK object
    // under `tv_sdk` instead of `mobile_sdk`.
    func test_payload_onTvOS_carriesSdkUnderTvSdk() throws {
        let cxRum = try XCTUnwrap(makeSUT(currentTime: Date(), eventType: "log")?.build())
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "tvos")
        let payload = builder.build()

        XCTAssertEqual(payload[Keys.platform.rawValue] as? String, "tv")
        let tvSdk = try XCTUnwrap(payload["tv_sdk"] as? [String: Any])
        XCTAssertEqual(tvSdk["sdk_version"] as? String, cxRum.mobileSDK.sdkFramework.version)
        XCTAssertEqual(tvSdk["framework"] as? String, "swift")
        // The injected `os` only picks the key names; the os value comes from MobileSDK,
        // which reads the real host. tool/run_tvos_smoke.sh checks `tvos` end to end.
        XCTAssertEqual(tvSdk["os"] as? String, cxRum.mobileSDK.getDictionary()[Keys.operatingSystem.rawValue] as? String)
        XCTAssertNil(payload["mobile_sdk"])
    }

    // The SDK object is one dictionary under either key, so a hybrid app's framework version
    // goes wherever its plugin version does.
    func test_payload_hybridFrameworkVersion_travelsWithTheSdkObjectOnEveryPlatform() throws {
        let previous = CoralogixRum.mobileSDK
        defer { CoralogixRum.mobileSDK = previous }
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .reactNative(version: "0.4.0", frameworkVersion: "0.73.8"))
        let cxRum = try XCTUnwrap(makeSUT(currentTime: Date(), eventType: "log")?.build())

        var iosBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "ios")
        let mobileSdk = try XCTUnwrap(iosBuilder.build()["mobile_sdk"] as? [String: Any])
        XCTAssertEqual(mobileSdk["framework_version"] as? String, "0.73.8")
        XCTAssertEqual(mobileSdk["sdk_version"] as? String, "0.4.0")
        XCTAssertEqual(mobileSdk["framework"] as? String, "react-native")

        var tvBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "tvos")
        let tvSdk = try XCTUnwrap(tvBuilder.build()["tv_sdk"] as? [String: Any])
        XCTAssertEqual(tvSdk["framework_version"] as? String, "0.73.8")
        XCTAssertEqual(tvSdk["sdk_version"] as? String, "0.4.0")
    }

    func test_payload_onTvOS_omitsBatteryButKeepsUserAgent() throws {
        let cxRum = try XCTUnwrap(makeSUT(currentTime: Date(), eventType: "log")?.build())

        var tvBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "tvos")
        let tv = tvBuilder.build()
        let tvState = try XCTUnwrap(tv[Keys.deviceState.rawValue] as? [String: Any])
        let tvDevice = try XCTUnwrap(tv[Keys.deviceContext.rawValue] as? [String: Any])
        XCTAssertEqual(Set(tvState.keys), [Keys.networkType.rawValue])
        XCTAssertEqual(Set(tvDevice.keys), Set(cxRum.deviceContext.getDictionary().keys))
        XCTAssertEqual(tvDevice[Keys.userAgent.rawValue] as? String, UserAgentManager.shared.getUserAgent())

        var iosBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "ios")
        let ios = iosBuilder.build()
        let iosState = try XCTUnwrap(ios[Keys.deviceState.rawValue] as? [String: Any])
        let iosDevice = try XCTUnwrap(ios[Keys.deviceContext.rawValue] as? [String: Any])
        XCTAssertEqual(iosState[Keys.battery.rawValue] as? String, cxRum.deviceState.battery)
        XCTAssertEqual(iosDevice[Keys.userAgent.rawValue] as? String, cxRum.deviceContext.userAgent)
    }

    /// The payload `beforeSend` sees is complete on tvOS too; the `tv` shape is applied on
    /// upload (`TvInteractionShapeTests`).
    func test_payload_interaction_onTvOS_keepsEveryFieldForBeforeSend_uploadKeepsOnlyTvSchemaFields() throws {
        let tapObject: [String: Any] = [
            Keys.eventName.rawValue: "scroll",
            Keys.targetElement.rawValue: "UICollectionView",
            Keys.elementId.rawValue: "rail",
            Keys.elementClasses.rawValue: "UICollectionView",
            Keys.scrollDirection.rawValue: "down",
            Keys.isMaskedElement.rawValue: true
        ]
        let attrs = [Keys.tapObject.rawValue: AttributeValue(Helper.convertDictionaryToJsonString(dict: tapObject))]
        let cxRum = try XCTUnwrap(makeSUT(currentTime: Date(), eventType: "user-interaction",
                                          extraAttributes: attrs)?.build())

        var tvBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "tvos")
        let tv = try XCTUnwrap(tvBuilder.build()[Keys.interactionContext.rawValue] as? [String: Any])
        XCTAssertEqual(tv[Keys.isMaskedElement.rawValue] as? Bool, true)
        XCTAssertEqual(tv[Keys.scrollDirection.rawValue] as? String, "down")

        let sent = CxRumPayloadBuilder.tvInteractionFields(of: tv)
        XCTAssertEqual(Set(sent.keys), [Keys.eventName.rawValue, Keys.targetElement.rawValue,
                                        Keys.elementId.rawValue])
        XCTAssertEqual(sent[Keys.eventName.rawValue] as? String, "scroll")
        XCTAssertEqual(sent[Keys.elementId.rawValue] as? String, "rail")

        var iosBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "ios")
        let ios = try XCTUnwrap(iosBuilder.build()[Keys.interactionContext.rawValue] as? [String: Any])
        XCTAssertEqual(ios[Keys.isMaskedElement.rawValue] as? Bool, true)
        XCTAssertEqual(ios[Keys.scrollDirection.rawValue] as? String, "down")
        XCTAssertEqual(ios[Keys.elementClasses.rawValue] as? String, "UICollectionView")
    }

    func test_payload_vitals_goUnderTvVitalsContextOnlyOnTvOS() throws {
        let vitals: [String: AttributeValue] = [Keys.mobileVitalsType.rawValue: AttributeValue("{\"cpu\":12}")]
        let cxRum = try XCTUnwrap(makeSUT(currentTime: Date(), eventType: "mobile-vitals",
                                          extraAttributes: vitals)?.build())

        var tvBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "tvos")
        let tvPayload = tvBuilder.build()
        XCTAssertEqual(tvPayload["tv_vitals_context"] as? [String: Int], ["cpu": 12])
        XCTAssertNil(tvPayload["mobile_vitals_context"])

        var iosBuilder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "ios")
        let iosPayload = iosBuilder.build()
        XCTAssertEqual(iosPayload["mobile_vitals_context"] as? [String: Int], ["cpu": 12])
        XCTAssertNil(iosPayload["tv_vitals_context"])
    }

    func test_payload_onIOS_keepsMobileSchema() throws {
        let cxRum = try XCTUnwrap(makeSUT(currentTime: Date(), eventType: "log")?.build())
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager, os: "ios")
        let payload = builder.build()

        XCTAssertEqual(payload[Keys.platform.rawValue] as? String, "mobile")
        let mobileSdk = try XCTUnwrap(payload["mobile_sdk"] as? [String: Any])
        XCTAssertEqual(mobileSdk[Keys.sdkVersion.rawValue] as? String, cxRum.mobileSDK.sdkFramework.version)
        XCTAssertEqual(payload[Keys.isNavigationEvent.rawValue] as? Bool, false)
        XCTAssertNil(payload["tv_sdk"])
    }

    func test_payload_emitsViewNumberAtTopLevelWhenPresent() {
        mockViewManager = MockViewManager(keyChain: MockKeyChain())
        mockViewManager.set(cxView: CXView(state: .notifyOnAppear, name: "Home"))
        mockViewManager.set(cxView: CXView(state: .notifyOnAppear, name: "Settings"))

        guard let cxRum = makeSUT(currentTime: Date(), eventType: "log")?.build() else {
            return XCTFail("build() returned nil")
        }
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager)
        let payload = builder.build()

        XCTAssertEqual(payload[Keys.viewNumber.rawValue] as? Int, 1)

        // Must NOT be nested under view_context.
        let vc = payload[Keys.viewContext.rawValue] as? [String: Any]
        XCTAssertNil(vc?[Keys.viewNumber.rawValue],
                     "view_number must not be nested under view_context")
    }

    func test_payload_omitsViewNumberWhenNoViewYet() {
        mockViewManager = MockViewManager(keyChain: MockKeyChain())
        // No views set — viewNumber should be nil.

        guard let cxRum = makeSUT(currentTime: Date(), eventType: "log")?.build() else {
            return XCTFail("build() returned nil")
        }
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: mockViewManager)
        let payload = builder.build()

        XCTAssertNil(payload[Keys.viewNumber.rawValue],
                     "view_number must be entirely absent from the payload when no view has appeared yet")
    }

    // MARK: - Crash span timestamp is anchored to the crash time
    //
    // The RUM event timestamp is derived from the span start time, but build()
    // clamps it up to session_creation_date. These pin the coupling behind the
    // crash fix: only when the crash span is attributed to the session that was
    // live *before* the crash (creation date < crash time) does the crash-time
    // timestamp survive. Leaving it under the relaunch session drags it forward.

    func test_build_crashSpan_keepsCrashTimestamp_whenSessionPredatesCrash() {
        let crashTime = Date(timeIntervalSince1970: 1_700_000_000)
        let sessionCreatedBeforeCrash = crashTime.addingTimeInterval(-120).timeIntervalSince1970

        guard let cxRum = makeCrashSUT(startTime: crashTime,
                                       sessionId: "crashed-session",
                                       sessionCreationDate: sessionCreatedBeforeCrash)?.build() else {
            return XCTFail("build() returned nil")
        }

        XCTAssertEqual(cxRum.sessionContext?.sessionId, "crashed-session",
            "Crash span must be attributed to the session that crashed")
        XCTAssertEqual(cxRum.timeStamp, crashTime.timeIntervalSince1970, accuracy: 0.001,
            "Crash event must report the crash time, not be clamped forward to the session creation date")
    }

    func test_build_crashSpan_timestampClampedForward_whenSessionPostdatesCrash() {
        // Pre-fix behaviour: the crash is left under the relaunch session, whose
        // creation date is AFTER the crash. build() then clamps the crash time
        // forward — which is why the session fix is a prerequisite for the timestamp.
        let crashTime = Date(timeIntervalSince1970: 1_700_000_000)
        let sessionCreatedAfterCrash = crashTime.addingTimeInterval(120).timeIntervalSince1970

        guard let cxRum = makeCrashSUT(startTime: crashTime,
                                       sessionId: "relaunch-session",
                                       sessionCreationDate: sessionCreatedAfterCrash)?.build() else {
            return XCTFail("build() returned nil")
        }

        XCTAssertEqual(cxRum.timeStamp, sessionCreatedAfterCrash, accuracy: 0.001,
            "A relaunch session created after the crash drags the crash timestamp forward — the bug the session fix prevents")
    }

    private func makeCrashSUT(startTime: Date,
                              sessionId: String,
                              sessionCreationDate: TimeInterval) -> CxRumBuilder? {
        let otel = MockSpanData(attributes: [
            Keys.severity.rawValue: AttributeValue("5"),
            Keys.eventType.rawValue: AttributeValue("error"),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.sessionId.rawValue: AttributeValue(sessionId),
            Keys.sessionCreationDate.rawValue: AttributeValue("\(Int(sessionCreationDate))")
        ], startTime: startTime, endTime: startTime, spanId: "20", traceId: "30", name: "testSpan", kind: 1)

        let userContext = UserContext(userId: "12345", userName: "John Doe",
                                      userEmail: "john.doe@example.com", userMetadata: [:])
        let options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                               userContext: userContext,
                                               environment: "PROD",
                                               application: "TestApp-iOS",
                                               version: "1.0",
                                               publicKey: "token",
                                               debug: true)
        return CxRumBuilder(otel: otel,
                            versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                            sessionManager: mockSessionManager,
                            viewManager: mockViewManager,
                            networkManager: NetworkManager(),
                            options: options)
    }

    // MARK: - A span reported under a session that is no longer live
    //
    // The live counters and snapshot throttle describe the live session ("session_001" here).
    // A span reported under another session — a crash recovered on the next launch, a span
    // restored to the previous session by pid, a span exported after a rotation — must leave
    // them alone and carry the counts its own session last persisted, or no snapshot at all.

    private let crashedSessionRecord = SessionSnapshotRecord(sessionId: "crashed-session",
                                                             errorCount: 2,
                                                             viewCount: 4,
                                                             actionCount: 7,
                                                             hasRecording: true)

    /// "session_001" live, over the records the previous launch persisted.
    private func makeSessionManager(snapshots: URL = SessionSnapshotStore.temporaryDirectory(),
                                    previousLaunchRecord: SessionSnapshotRecord? = nil,
                                    liveSessionId: String = "session_001") -> MockSessionManager {
        MockSessionManager(snapshotStore: .relaunched(after: previousLaunchRecord, directory: snapshots))
            .makeLive(sessionId: liveSessionId)
    }

    private func makeSpan(sessionId: String,
                          severity: CoralogixLogSeverity = .error,
                          eventType: String = "error",
                          extraAttributes: [String: AttributeValue] = [:]) -> MockSpanData {
        let attributes: [String: AttributeValue] = [
            Keys.severity.rawValue: AttributeValue("\(severity.rawValue)"),
            Keys.eventType.rawValue: AttributeValue(eventType),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.sessionId.rawValue: AttributeValue(sessionId),
            Keys.sessionCreationDate.rawValue: AttributeValue("1609459200")
        ]
        return MockSpanData(attributes: attributes.merging(extraAttributes) { _, extra in extra },
                            startTime: Date(), endTime: Date(),
                            spanId: "20", traceId: "30", name: "testSpan", kind: 1)
    }

    private func build(_ otel: MockSpanData) -> CxRum? {
        let options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                               userContext: nil,
                                               environment: "PROD",
                                               application: "TestApp-iOS",
                                               version: "1.0",
                                               publicKey: "token",
                                               debug: true)
        return CxRumBuilder(otel: otel,
                            versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                            sessionManager: mockSessionManager,
                            viewManager: mockViewManager,
                            networkManager: NetworkManager(),
                            options: options).build()
    }

    func test_build_crashOfAnotherSession_snapshotIsThatSessionsRecordPlusTheCrash() throws {
        mockSessionManager = makeSessionManager(previousLaunchRecord: crashedSessionRecord)
        mockSessionManager.errorCount = 5
        let liveSnapshotTime = Date(timeIntervalSince1970: 1_700_000_000)
        mockSessionManager.lastSnapshotTime = liveSnapshotTime

        let cxRum = try XCTUnwrap(build(makeSpan(sessionId: "crashed-session")))

        XCTAssertEqual(cxRum.sessionContext?.sessionId, "crashed-session")
        let snapshot = try XCTUnwrap(cxRum.snapshotContext)
        XCTAssertEqual(snapshot.errorCount, 3, "The crashed session's persisted errors plus the crash itself")
        XCTAssertEqual(snapshot.viewCount, 4)
        XCTAssertEqual(snapshot.actionCount, 7)
        XCTAssertTrue(snapshot.hasRecording)
        XCTAssertEqual(mockSessionManager.errorCount, 5, "The live session must not count the crash")
        XCTAssertEqual(mockSessionManager.lastSnapshotTime, liveSnapshotTime,
                       "The live session's snapshot throttle must not be reset by another session's span")
    }

    func test_build_crashOfAnotherSession_withNoRecord_carriesNoSnapshot() throws {
        mockSessionManager = makeSessionManager(previousLaunchRecord: nil)

        let cxRum = try XCTUnwrap(build(makeSpan(sessionId: "crashed-session")))

        XCTAssertEqual(cxRum.sessionContext?.sessionId, "crashed-session")
        XCTAssertNil(cxRum.snapshotContext,
                     "With no record of the crashed session, the live session's counters must not stand in")
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0)
    }

    func test_build_crashOfAnotherSession_withRecordOfADifferentSession_carriesNoSnapshot() throws {
        let olderRecord = SessionSnapshotRecord(sessionId: "older-session", errorCount: 9,
                                                viewCount: 9, actionCount: 9, hasRecording: false)
        mockSessionManager = makeSessionManager(previousLaunchRecord: olderRecord)

        let cxRum = try XCTUnwrap(build(makeSpan(sessionId: "crashed-session")))

        XCTAssertNil(cxRum.snapshotContext, "A record of another session must not describe the crashed one")
    }

    func test_build_afterARecoveredCrash_newSessionsFirstSnapshotCountsNoErrors() throws {
        mockSessionManager = makeSessionManager(previousLaunchRecord: crashedSessionRecord)
        _ = build(makeSpan(sessionId: "crashed-session"))

        let firstLiveEvent = try XCTUnwrap(build(makeSpan(sessionId: "session_001", severity: .info, eventType: "log")))

        let snapshot = try XCTUnwrap(firstLiveEvent.snapshotContext,
                                     "The new session's first event still gets its first snapshot")
        XCTAssertEqual(snapshot.errorCount, 0)
    }

    func test_build_secondErrorOfARetiredSession_countsOnFromTheFirst() throws {
        mockSessionManager = makeSessionManager(previousLaunchRecord: crashedSessionRecord)

        let first = try XCTUnwrap(build(makeSpan(sessionId: "crashed-session"))?.snapshotContext)
        let second = try XCTUnwrap(build(makeSpan(sessionId: "crashed-session"))?.snapshotContext)

        XCTAssertEqual([first.errorCount, second.errorCount], [3, 4])
    }

    func test_build_spanRestoredToPreviousSessionByPid_usesThatSessionsRecord() throws {
        mockSessionManager = makeSessionManager(previousLaunchRecord: crashedSessionRecord)
        let restored = makeSpan(sessionId: "session_001", extraAttributes: [
            Keys.pid.rawValue: AttributeValue("4242"),
            Keys.prevPid.rawValue: AttributeValue("4242"),
            Keys.prevSessionId.rawValue: AttributeValue("crashed-session"),
            Keys.prevSessionCreationDate.rawValue: AttributeValue("1609459100")
        ])

        let cxRum = try XCTUnwrap(build(restored))

        XCTAssertEqual(cxRum.sessionContext?.sessionId, "crashed-session",
                       "Precondition: pid == prev_pid reports the previous session")
        XCTAssertEqual(cxRum.snapshotContext?.errorCount, 3)
        XCTAssertEqual(mockSessionManager.incrementErrorCounterCallCount, 0)
    }

    func test_build_spanExportedAfterRotation_usesItsSessionsLastRecord() throws {
        mockSessionManager = makeSessionManager(liveSessionId: "session_001")
        // What the recorder wrote: the rotated-out session's record, then the new session's.
        mockSessionManager.snapshotStore.persist(SessionSnapshotRecord(sessionId: "rotated-out-session", errorCount: 1,
                                                                       viewCount: 1, actionCount: 0, hasRecording: false))
        mockSessionManager.snapshotStore.persist(.empty(sessionId: "session_001"))

        let lateSpan = try XCTUnwrap(build(makeSpan(sessionId: "rotated-out-session")))

        XCTAssertEqual(lateSpan.snapshotContext?.errorCount, 2,
                       "The rotated-out session's own error count, plus this error")
        XCTAssertEqual(mockSessionManager.errorCount, 0, "The new session must not count the late error")
    }

    func test_build_liveSnapshotDecidedBeforeARotation_leavesTheNewSessionInTheSlot() throws {
        let snapshots = SessionSnapshotStore.temporaryDirectory()
        mockSessionManager = makeSessionManager(snapshots: snapshots, liveSessionId: "session_001")
        // The span was judged live, then the rotation ran and the recorder wrote the new session.
        mockSessionManager.snapshotStore.persist(.empty(sessionId: "session_001"))
        mockSessionManager.snapshotStore.persist(.empty(sessionId: "next-session"))

        _ = try XCTUnwrap(build(makeSpan(sessionId: "session_001"))?.snapshotContext,
                          "Precondition: the error emits a live snapshot")

        let nextLaunch = SessionSnapshotStore.temporary(directory: snapshots, launchId: "next-launch")
        XCTAssertEqual(nextLaunch.record(for: "next-session"), .empty(sessionId: "next-session"),
                       "A crash in the new session must recover the new session's record")
    }

    // MARK: - View frozen at creation wins over the live ViewManager at export

    func test_build_viewName_frozenAttributeWins_overLiveViewManager() {
        // Live ViewManager has moved to a different screen since the event fired.
        let live = MockViewManager(keyChain: MockKeyChain())
        live.set(cxView: CXView(state: .notifyOnAppear, name: "HomeAfterNavigation"))

        guard let cxRum = makeFrozenSUT(frozenViewName: "CheckoutAtEventTime", viewManager: live)?.build() else {
            return XCTFail("build() returned nil")
        }
        XCTAssertEqual(cxRum.viewName, "CheckoutAtEventTime")

        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: live)
        let payload = builder.build()
        let vc = payload[Keys.viewContext.rawValue] as? [String: Any]
        XCTAssertEqual(vc?[Keys.view.rawValue] as? String, "CheckoutAtEventTime",
                       "view_context must reflect the screen frozen at event time, not the live view at export")
    }

    func test_build_viewNumber_frozenAttributeWins_andParsesFromStringDescription() {
        let live = MockViewManager(keyChain: MockKeyChain())
        live.set(cxView: CXView(state: .notifyOnAppear, name: "Home")) // live number would be 0

        guard let cxRum = makeFrozenSUT(frozenViewName: "Checkout", frozenViewNumber: 7, viewManager: live)?.build() else {
            return XCTFail("build() returned nil")
        }
        XCTAssertEqual(cxRum.viewNumber, 7,
                       "frozen view_number must win and parse back from its AttributeValue String description")
    }

    func test_build_viewName_frozenEmptyString_staysEmptyEvenIfViewAppearsByExport() {
        let live = MockViewManager(keyChain: MockKeyChain())
        live.set(cxView: CXView(state: .notifyOnAppear, name: "AppearedByExportTime"))

        // Event fired before any view appeared: the SDK freezes "" (Keys.undefined).
        guard let cxRum = makeFrozenSUT(frozenViewName: "", viewManager: live)?.build() else {
            return XCTFail("build() returned nil")
        }
        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: live)
        let payload = builder.build()
        let vc = payload[Keys.viewContext.rawValue] as? [String: Any]
        XCTAssertEqual(vc?[Keys.view.rawValue] as? String, "",
                       "a pre-first-view event stays empty and must not be back-filled from the live view at export")
    }

    func test_build_noFrozenView_fallsBackToLiveViewManager() {
        let live = MockViewManager(keyChain: MockKeyChain())
        live.set(cxView: CXView(state: .notifyOnAppear, name: "Home"))
        live.set(cxView: CXView(state: .notifyOnAppear, name: "Settings")) // number 1

        // No frozen attribute on the span (e.g. a hybrid-bridge span).
        guard let cxRum = makeFrozenSUT(frozenViewName: nil, viewManager: live)?.build() else {
            return XCTFail("build() returned nil")
        }
        XCTAssertNil(cxRum.viewName, "hybrid/external spans carry no frozen view")

        var builder = CxRumPayloadBuilder(rum: cxRum, viewManager: live)
        let payload = builder.build()
        let vc = payload[Keys.viewContext.rawValue] as? [String: Any]
        XCTAssertEqual(vc?[Keys.view.rawValue] as? String, "Settings",
                       "with no frozen view, view_context falls back to the live ViewManager (pre-freeze parity)")
        XCTAssertEqual(cxRum.viewNumber, 1, "view_number also falls back to the live ViewManager")
    }

    private func makeFrozenSUT(eventType: String = "log",
                               frozenViewName: String?,
                               frozenViewNumber: Int? = nil,
                               viewManager: ViewManager) -> CxRumBuilder? {
        var attrs: [String: Any] = [
            Keys.severity.rawValue: AttributeValue("3"),
            Keys.eventType.rawValue: AttributeValue(eventType),
            Keys.source.rawValue: AttributeValue("console"),
            Keys.environment.rawValue: AttributeValue("prod"),
            Keys.sessionId.rawValue: AttributeValue("session_001"),
            Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)
        ]
        // Mirror production: view name is a string attribute, view number an int — both come
        // back through getAttribute as their String description.
        if let frozenViewName { attrs[Keys.spanViewName.rawValue] = AttributeValue(frozenViewName) }
        if let frozenViewNumber { attrs[Keys.spanViewNumber.rawValue] = AttributeValue.int(frozenViewNumber) }

        let otel = MockSpanData(attributes: attrs,
                                startTime: Date(), endTime: Date(),
                                spanId: "20", traceId: "30", name: "testSpan", kind: 1)

        let options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                               userContext: nil,
                                               environment: "PROD",
                                               application: "TestApp-iOS",
                                               version: "1.0",
                                               publicKey: "token",
                                               debug: true)
        return CxRumBuilder(otel: otel,
                            versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                            sessionManager: mockSessionManager,
                            viewManager: viewManager,
                            networkManager: NetworkManager(),
                            options: options)
    }

    // Convenience overload that lets the new tests vary event type without touching the
    // original makeSUT() / its existing callers (which pin a "log" event for snapshot tests).
    private func makeSUT(currentTime: Date, eventType: String,
                         extraAttributes: [String: AttributeValue] = [:]) -> CxRumBuilder? {
        let endTime = Date()
        self.mockOtel = MockSpanData(attributes: [Keys.severity.rawValue: AttributeValue("3"),
                                                  Keys.eventType.rawValue: AttributeValue(eventType),
                                                  Keys.source.rawValue: AttributeValue("console"),
                                                  Keys.environment.rawValue: AttributeValue("prod"),
                                                  Keys.userId.rawValue: AttributeValue("12345"),
                                                  Keys.userName.rawValue: AttributeValue("John Doe"),
                                                  Keys.userEmail.rawValue: AttributeValue("john.doe@example.com"),
                                                  Keys.sessionId.rawValue: AttributeValue("session_001"),
                                                  Keys.sessionCreationDate.rawValue: AttributeValue(1609459200)]
                                        .merging(extraAttributes) { _, extra in extra },
                                     startTime: currentTime,
                                     endTime: endTime,
                                     spanId: "20",
                                     traceId: "30",
                                     name: "testSpan",
                                     kind: 1,
                                     statusCode: ["status": "ok"],
                                     resources: [:])

        let userContext = UserContext(userId: "12345",
                                      userName: "John Doe",
                                      userEmail: "john.doe@example.com",
                                      userMetadata: ["userId": "12345"])

        options = CoralogixExporterOptions(coralogixDomain: CoralogixDomain.US2,
                                           userContext: userContext,
                                           environment: "PROD",
                                           application: "TestApp-iOS",
                                           version: "1.0",
                                           publicKey: "token",
                                           ignoreUrls: [],
                                           ignoreErrors: [],
                                           labels: ["key": "value"],
                                           debug: true)
        guard let options = options else { return nil }

        return CxRumBuilder(otel: mockOtel,
                            versionMetadata: VersionMetadata(appName: "Test", appVersion: "1.0"),
                            sessionManager: mockSessionManager,
                            viewManager: mockViewManager,
                            networkManager: NetworkManager(),
                            options: options)
    }
}
