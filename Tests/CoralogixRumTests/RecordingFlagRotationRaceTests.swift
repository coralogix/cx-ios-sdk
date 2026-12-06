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
//        by tests only. `markRecorded(_:)` calls it once per call, after it has read which session
//        is live and before it changes any live-session state (`hasRecording` or whatever replaces
//        it). In the fixed design — the check against the message's own session id and the set
//        done as one step under the lock a rotation takes — the hook runs inside that step. If the
//        fixed design changes no live-session state at all (the live flag derived from the
//        recorded memory), the hook runs after the session joins that memory, before return.
//        It must not be called anywhere else, and calling it before the live-session read is not
//        allowed: that placement would let this test pass over the race it exists to catch.
//
//  The test rotates from inside the hook on another thread and gives that rotation 0.5 s to finish
//  before letting `markRecorded` go on. A rotation that completes inside the hook (no lock held)
//  and one that blocks until `markRecorded` is done (lock held) are both accepted: only the
//  outcome is pinned — A's record says recorded, B's record and the live flag say not.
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
        sm.afterRecordedSessionRead = {
            hookCalls.increment()
            rotation.enter()
            DispatchQueue.global().async {
                rum.createNewSession()
                rotation.leave()
            }
            // Lets an unlocked rotation finish here; a locked one waits for markRecorded instead.
            _ = rotation.wait(timeout: .now() + 0.5)
        }

        CoralogixRum.publish(.recordingStarted(sessionId: a))
        CoralogixRum.drainBus()
        XCTAssertEqual(rotation.wait(timeout: .now() + 5), .success, "fixture: the rotation finished")
        rum.flush()
        try XCTUnwrap(rum.coralogixExporter).sessionRecorder.waitForPendingWrites()

        XCTAssertEqual(hookCalls.value, 1, "fixture: markRecorded reached the hook once")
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
