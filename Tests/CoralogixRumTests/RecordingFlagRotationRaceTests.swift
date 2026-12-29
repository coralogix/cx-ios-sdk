//
//  RecordingFlagRotationRaceTests.swift
//
//  A RecordingStarted for session A that races a rotation to session B must flag A, never B.
//  `markRecorded` decides whether the message's session is the live one, then sets the live
//  flag; a rotation that lands between the two used to end A with no recording and leave B
//  flagged — in the saved records and in the snapshot a crash or error reports.
//
//  COMPILE-RED: this file is the only one that needs a new symbol.
//
//  SANCTIONED SYMBOLS (the implementation may create exactly this; the test uses nothing else new):
//
//    `SessionManager.afterRecordedSessionRead: (() -> Void)?` — internal, nil in production, set
//        by tests only. `markRecorded(_:)` checks the message's own session id against the live
//        session and sets the live flag as one step, holding the session lock a rotation takes.
//        The hook is called once per call, inside that step, after the live-session read and
//        before the set — never before the read, never outside the lock, nowhere else.
//
//  The test rotates from inside the hook on another thread. With the lock held, that rotation
//  cannot finish until `markRecorded` returns: the hook's 0.5 s wait for it must time out. Then
//  A's record says recorded, B's record and the live flag say not.
//

import XCTest
@_spi(RumBus) @testable import Coralogix

final class RecordingFlagRotationRaceTests: XCTestCase {

    private var rum: CoralogixRum?

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
        // The bus is process-wide: leave it with no sticky state and no RUM handler.
        CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: [])).shutdown()
        CoralogixRum.drainBus()
    }

    override func tearDown() {
        rum?.sessionManager?.afterRecordedSessionRead = nil
        rum?.shutdown()
        rum = nil
        CoralogixRum.drainBus()
        CoralogixRum.isInitialized = false
        super.tearDown()
    }

    /// RED-now. RecordingStarted(A) with a rotation to B landing inside `markRecorded`: A's saved
    /// record is true, B's saved record is false, and the live flag (B's) is false.
    func testRecordingStarted_racingARotation_flagsItsOwnSession_notTheNewOne() throws {
        let sm = SessionManager(snapshotStore: .temporary(launchId: "race-launch"))
        let rum = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []), sessionManager: sm)
        self.rum = rum
        try XCTUnwrap(rum.coralogixExporter).spanUploader = CapturingSpanUploader()
        let a = try XCTUnwrap(sm.currentSessionId)

        let rotation = DispatchGroup()
        let hookCalls = Counter()
        let duringHook = Box<DispatchTimeoutResult>()
        sm.afterRecordedSessionRead = {
            hookCalls.increment()
            rotation.enter()
            DispatchQueue.global().async {
                rum.createNewSession()
                rotation.leave()
            }
            // Held by markRecorded's lock, the rotation cannot finish while the hook runs.
            duringHook.set(rotation.wait(timeout: .now() + 0.5))
        }

        CoralogixRum.publish(.recordingStarted(sessionId: a))
        CoralogixRum.drainBus()
        XCTAssertEqual(rotation.wait(timeout: .now() + 5), .success, "fixture: the rotation finished")
        let flushed = expectation(description: "flushed")
        rum.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 10)
        try XCTUnwrap(rum.coralogixExporter).sessionRecorder.waitForPendingWrites()

        XCTAssertEqual(hookCalls.value, 1, "fixture: markRecorded reached the hook once")
        XCTAssertEqual(duringHook.value, .timedOut, "the rotation waits for markRecorded's check-and-set")
        let b = try XCTUnwrap(sm.currentSessionId)
        XCTAssertNotEqual(a, b, "fixture: rotated to a new session")

        XCTAssertEqual(sm.snapshotStore.record(for: a)?.hasRecording, true, "A was recorded: its final record says so")
        XCTAssertEqual(sm.snapshotStore.record(for: b)?.hasRecording, false, "B was never recorded")
        XCTAssertFalse(sm.doesSessionHasRecording(), "the live session (B) is not flagged")
        XCTAssertTrue(sm.hasRecording(forSession: a), "events of A still report the recording")
        XCTAssertFalse(sm.hasRecording(forSession: b), "events of B do not")
    }
}

private final class Counter {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

private final class Box<Value> {
    private let lock = NSLock()
    private var stored: Value?
    var value: Value? { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
}
