//
//  ReplayMessagesTests.swift
//
//  How RUM reacts to what the session-replay wrapper tells it over the RUM bus (recording state,
//  screenshots, replay settings), the shared mask tag resolved by name, and the internal header
//  that keeps replay's own uploads out of network instrumentation.
//
//  SANCTIONED SYMBOLS (the implementation may create exactly these; the tests use nothing else new):
//
//    UIView.cxMask becomes `@objc` — same Swift signature, same storage (one associated object),
//        so `value(forKey: "cxMask")`, `setValue(_:forKey: "cxMask")`,
//        `responds(to: NSSelectorFromString("cxMask"))` and `"setCxMask:"` reach it.
//    `ScreenshotContext.page` is removed (property and wire key). These tests write the stored
//        attribute as the literal "page", so `Keys.page` may go too.
//    Anything internal the coder needs to route the messages (a handler installed with the existing
//    `RumBus.setRumHandler(_:)`, a per-session recording memory, an internal-event name/data
//    attribute on the span). No new test seam: the tests drive `CoralogixRum.publish(_:)`,
//    `CoralogixRum.drainBus()`, `CoralogixExporter.export(spans:explicitTimeout:)`, `flush()`,
//    `setNetworkRequestContext(dictionary:)` and `URLSession`.
//
//  The reshaped bus types are sanctioned in `RumBusTests.swift` (`recordingStateChanged` replaces
//  `recordingStopped`; `currentState` carries the upload config and no screen). `InternalContext.data` may
//  hold a plain string as well as an object (the recording log's `data` is the bare reason string).
//
//  WIRE SHAPES these tests pin:
//    screenshot event: `event_context.type == "screenshot"`, `screenshot_context.screenshotId` is the
//        message's id, `screenshot_context.isManual` is always true, `screenshot_context.segmentTimestamp`
//        and `cx_rum.timestamp` are the message's `timestamp` (epoch ms), no `page` key;
//        `session_context.sessionId` is the message's session when that is RUM's current or previous one
//        (anything else is dropped), and the event is dropped when that session is sampled out.
//    recording log: `RecordingStateChanged` gives one `event_context.type == "internal"` event, severity
//        info, `internal_context.event` `"recording-start"` / `"recording-stop"`, `internal_context.data`
//        the bare reason string, under RUM's current session whatever the message's session id.
//    replay settings: `event_context.type == "internal"`, `internal_context.event == "session_replay_init"`,
//        `internal_context.data` is the settings object as sent (string -> String, number -> number,
//        bool -> Bool). In a sampled-out session it is sent only when excludeFromSampling is
//        non-empty, like init; never in a session held until an error. The startup event keeps `"init"`.
//    hasRecording: `session_context.hasRecording`, read against the event's own session id. RUM keeps it for
//        the current and the previous session, accepts a late RecordingStarted for the previous one, keeps it
//        across a re-init, and persists it so an event of that session on a later launch still carries it.
//        A late RecordingStarted for the previous session is persisted too: a later launch's
//        `SessionSnapshotStore.record(for:)` answers for that session with hasRecording true (a launch's file
//        may hold more than its latest record; no new symbol). After a relaunch, the previous session is
//        the one the last launch ended in (`SessionManager.lastLaunchSession`) until this launch first
//        rotates, as on Android, where it comes from the persisted last session.
//    internal header: `X-Coralogix-Internal: 1`, name matched case-insensitively; hybrid `request_headers`
//        checked as a dictionary and as a JSON string (a string that does not parse carries no header).
//
//  Every test is marked RED-now (fails until implemented) or GUARD (must stay true).
//

import XCTest
#if canImport(UIKit)
import UIKit
#endif
@_spi(RumBus) @testable import Coralogix

final class ReplayMessagesTests: XCTestCase {

    private var rums: [CoralogixRum] = []
    private var subscriptions: [RumBusSubscription] = []

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
        // The bus is process-wide: leave it with no sticky state and no RUM handler.
        CoralogixRum(options: Self.options()).shutdown()
        CoralogixRum.drainBus()
    }

    override func tearDown() {
        subscriptions.forEach { $0.cancel() }
        subscriptions = []
        rums.forEach { $0.shutdown() }
        rums = []
        CoralogixRum.drainBus()
        CoralogixRum.isInitialized = false
        super.tearDown()
    }

    // MARK: - Before init / after shutdown / live instance

    /// RED-now. A screenshot published before RUM starts is not buffered and not exported at init; one after init is.
    func testScreenshotBeforeInit_isDropped_afterInit_isHandled() throws {
        let sm = Self.sessionManager()
        let sessionId = try XCTUnwrap(sm.currentSessionId)
        CoralogixRum.publish(.screenshotTaken(screenshotId: "before-init", sessionId: sessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        let (rum, uploader) = try start(sm: sm)
        CoralogixRum.publish(.screenshotTaken(screenshotId: "after-init", sessionId: sessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        _ = try awaitEvent(rum, uploader, "screenshot after init") { Self.screenshotId(of: $0) == "after-init" }
        XCTAssertTrue(screenshots(uploader).filter { Self.screenshotId(of: $0) == "before-init" }.isEmpty,
                      "a message published before init was handled")
    }

    /// RED-now. RecordingStarted before init is not buffered: no trace once RUM starts on that session.
    func testRecordingStartedBeforeInit_isDropped() throws {
        let sm = Self.sessionManager()
        let sessionId = try XCTUnwrap(sm.currentSessionId)
        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()

        let (rum, uploader) = try start(sm: sm)
        XCTAssertEqual(try exportedHasRecording(sessionId, rum, uploader), false, "published before init")

        // Non-vacuous: the same message after init is handled.
        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()
        XCTAssertEqual(try exportedHasRecording(sessionId, rum, uploader), true)
    }

    /// RED-now. A screenshot published after shutdown is not buffered and not exported by a later init on the same session.
    func testScreenshotAfterShutdown_isDropped() throws {
        let sm = Self.sessionManager()
        let sessionId = try XCTUnwrap(sm.currentSessionId)
        let first = CoralogixRum(options: Self.options(), sessionManager: sm)
        first.shutdown()
        CoralogixRum.publish(.screenshotTaken(screenshotId: "after-shutdown", sessionId: sessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        // A re-init builds a fresh session manager, as the app's own re-init does; the shut-down one is blank.
        let (rum, uploader) = try start()
        let newSessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        CoralogixRum.publish(.screenshotTaken(screenshotId: "after-reinit", sessionId: newSessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        _ = try awaitEvent(rum, uploader, "screenshot after re-init") { Self.screenshotId(of: $0) == "after-reinit" }
        XCTAssertTrue(screenshots(uploader).filter { Self.screenshotId(of: $0) == "after-shutdown" }.isEmpty,
                      "a message published after shutdown was handled")
    }

    /// RED-now. With an older instance never shut down, only the live (newest) instance handles: one event, not two.
    func testOnlyTheLiveInstanceHandles() throws {
        let (older, olderUploader) = try start()
        CoralogixRum.isInitialized = false // forces a second live instance (otherwise unreachable) so the bus's live-instance check stays covered
        let (newer, newerUploader) = try start()
        let sessionId = try XCTUnwrap(newer.sessionManager?.currentSessionId)

        CoralogixRum.publish(.screenshotTaken(screenshotId: "live-only", sessionId: sessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        _ = try awaitEvent(newer, newerUploader, "screenshot") { Self.screenshotId(of: $0) == "live-only" }
        older.flush()
        newer.flush()
        let all = screenshots(olderUploader) + screenshots(newerUploader)
        XCTAssertEqual(all.filter { Self.screenshotId(of: $0) == "live-only" }.count, 1, "handled by more than one instance")
    }

    /// GUARD. A screenshot naming the older, superseded instance's session is neither the live instance's
    /// current nor its previous session: nothing.
    func testOlderInstancesSession_screenshotIsNotHandled() throws {
        let (older, olderUploader) = try start()
        let olderSession = try XCTUnwrap(older.sessionManager?.currentSessionId)
        CoralogixRum.isInitialized = false // forces a second live instance (otherwise unreachable) so the bus's live-instance check stays covered
        let (newer, newerUploader) = try start()
        let newerSession = try XCTUnwrap(newer.sessionManager?.currentSessionId)
        XCTAssertNotEqual(olderSession, newerSession, "fixture: two sessions")

        CoralogixRum.publish(.screenshotTaken(screenshotId: "older-session", sessionId: olderSession, timestamp: Self.nowMs()))
        CoralogixRum.publish(.screenshotTaken(screenshotId: "newer-session", sessionId: newerSession, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        _ = try awaitEvent(newer, newerUploader, "marker screenshot") { Self.screenshotId(of: $0) == "newer-session" }
        older.flush()
        newer.flush()
        let all = screenshots(olderUploader) + screenshots(newerUploader)
        XCTAssertFalse(all.contains { Self.screenshotId(of: $0) == "older-session" }, "a superseded instance handled it")
    }

    /// RED-now. With two instances started, ReplaySettings is reported once, by the newer (live) instance.
    func testReplaySettings_twoInstances_reportedOnceByTheLiveOne() throws {
        let (older, olderUploader) = try start()
        CoralogixRum.isInitialized = false // forces a second live instance (otherwise unreachable) so the bus's live-instance check stays covered
        let (newer, newerUploader) = try start()

        CoralogixRum.publish(.replaySettings(settings: Self.settings))
        CoralogixRum.drainBus()

        _ = try awaitEvent(newer, newerUploader, "session_replay_init") { Self.internalEventName(of: $0) == "session_replay_init" }
        older.flush()
        newer.flush()
        let isSettings: ([String: Any]) -> Bool = { Self.internalEventName(of: $0) == "session_replay_init" }
        XCTAssertEqual(olderUploader.cxRumPayloads().filter(isSettings).count, 0, "the superseded instance reported it")
        XCTAssertEqual(newerUploader.cxRumPayloads().filter(isSettings).count, 1, "reported once")
    }

    // MARK: - hasRecording

    /// RED-now. RecordingStarted for the current session: RUM's next event carries hasRecording true.
    func testRecordingStarted_nextEventCarriesHasRecording() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertEqual(try exportedHasRecording(sessionId, rum, uploader), false, "fixture: nothing recorded yet")

        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()

        rum.log(severity: .info, message: "after-recording-started")
        let log = try awaitEvent(rum, uploader, "log") { Self.logMessage(of: $0) == "after-recording-started" }
        XCTAssertEqual(Self.sessionId(of: log), sessionId)
        XCTAssertEqual(Self.hasRecording(of: log), true)
    }

    /// CX-71266 G-FA1. The session list reads hasRecording off SNAPSHOT events only, so a short session whose
    /// snapshots all left before replay's first upload looked unrecorded: RecordingStarted promotes the next event.
    func testRecordingStarted_promotesTheNextEventToASnapshot_once() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        func log(_ message: String) throws -> [String: Any] {
            rum.log(severity: .info, message: message)
            return try awaitEvent(rum, uploader, message) { Self.logMessage(of: $0) == message }
        }
        _ = try log("first") // the session's first event may be a natural snapshot
        let plain = try log("plain")
        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()
        let promoted = try log("promoted")
        let after = try log("after")

        XCTAssertNil(plain[Keys.isSnapshotEvent.rawValue], "fixture: a plain event is not a snapshot")
        XCTAssertEqual(promoted[Keys.isSnapshotEvent.rawValue] as? Bool, true, "the event after RecordingStarted was not promoted")
        XCTAssertEqual(Self.hasRecording(of: promoted), true)
        XCTAssertNil(after[Keys.isSnapshotEvent.rawValue], "the promotion was not one-shot")
    }

    /// RED-now (compile). A recording stop never clears the flag: only RecordingStarted touches it.
    func testRecordingStop_doesNotClearHasRecording() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.publish(.recordingStateChanged(sessionId: sessionId, state: .stop, reason: "api"))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(sessionId, rum, uploader), true)
    }

    /// GUARD. A recording start logs, but hasRecording waits for RecordingStarted (the first upload).
    func testRecordingStateStart_doesNotSetHasRecording() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        CoralogixRum.publish(.recordingStateChanged(sessionId: sessionId, state: .start, reason: "auto-start"))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(sessionId, rum, uploader), false)
    }

    /// GUARD. A RecordingStarted naming neither RUM's current nor its previous session is ignored.
    func testRecordingStarted_foreignSession_isIgnored() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        CoralogixRum.publish(.recordingStarted(sessionId: "not-a-rum-session"))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(sessionId, rum, uploader), false)
        XCTAssertEqual(try exportedHasRecording("not-a-rum-session", rum, uploader), false)
    }

    /// RED-now. A late RecordingStarted for the previous session, arriving after rotation, is accepted: that
    /// session's events not yet exported carry the flag; the current session's do not.
    func testRecordingStarted_forThePreviousSessionAfterRotation_isAccepted() throws {
        let (rum, uploader) = try start()
        let first = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        rum.createNewSession()
        let second = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertNotEqual(first, second, "fixture: rotated")

        CoralogixRum.publish(.recordingStarted(sessionId: first))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(first, rum, uploader), true, "the previous session recorded")
        XCTAssertEqual(try exportedHasRecording(second, rum, uploader), false, "the current session has not")
    }

    /// GUARD (the non-vacuous half: the previous session is accepted). Two rotations later the first session is
    /// neither current nor previous: its late RecordingStarted is dropped.
    func testRecordingStarted_forASessionTwoRotationsBack_isDropped() throws {
        let (rum, uploader) = try start()
        let first = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        rum.createNewSession()
        let second = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        rum.createNewSession()
        let third = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertEqual(Set([first, second, third]).count, 3, "fixture: three sessions")

        CoralogixRum.publish(.recordingStarted(sessionId: first))
        CoralogixRum.publish(.recordingStarted(sessionId: second))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(first, rum, uploader), false, "two rotations back")
        XCTAssertEqual(try exportedHasRecording(second, rum, uploader), true, "the previous session")
    }

    /// RED-now. After rotation a late event of the recorded session still carries true; the new session's carries false.
    func testRotation_previousSessionKeepsItsFlag_newSessionStartsFalse() throws {
        let (rum, uploader) = try start()
        let first = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        CoralogixRum.publish(.recordingStarted(sessionId: first))
        CoralogixRum.drainBus()

        rum.createNewSession()
        let second = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertNotEqual(first, second, "fixture: rotated")

        XCTAssertEqual(try exportedHasRecording(first, rum, uploader), true, "a late event of the recorded session")
        XCTAssertEqual(try exportedHasRecording(second, rum, uploader), false, "the new session has not recorded")
    }

    /// RED-now. RUM remembers the latest two recorded sessions: a third evicts the oldest.
    func testThirdRecordedSession_evictsTheOldest() throws {
        let (rum, uploader) = try start()
        var ids: [String] = []
        for index in 0..<3 {
            if index > 0 { rum.createNewSession() }
            let id = try XCTUnwrap(rum.sessionManager?.currentSessionId)
            ids.append(id)
            CoralogixRum.publish(.recordingStarted(sessionId: id))
            CoralogixRum.drainBus()
        }
        XCTAssertEqual(Set(ids).count, 3, "fixture: three sessions")

        XCTAssertEqual(try exportedHasRecording(ids[0], rum, uploader), false, "the oldest is forgotten")
        XCTAssertEqual(try exportedHasRecording(ids[1], rum, uploader), true, "the previous session is remembered")
        XCTAssertEqual(try exportedHasRecording(ids[2], rum, uploader), true, "the current session")
    }

    /// RED-now. A re-init keeps the memory: an event naming the session recorded before it still reports true.
    func testReinit_keepsTheRecordingMemory() throws {
        let (first, firstUploader) = try start()
        let sessionId = try XCTUnwrap(first.sessionManager?.currentSessionId)
        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()
        XCTAssertEqual(try exportedHasRecording(sessionId, first, firstUploader), true, "fixture: recorded")
        first.shutdown()

        let (second, secondUploader) = try start()
        XCTAssertEqual(try exportedHasRecording(sessionId, second, secondUploader), true)
    }

    /// RED-now. Persisted for crash recovery: on a later launch, an event of a session the earlier launch
    /// recorded (a recovered crash or ANR is reported under that session) still carries hasRecording true.
    func testLaterLaunch_eventOfARecordedSessionOfAnEarlierLaunch_carriesHasRecording() throws {
        let recorded = SessionSnapshotRecord(sessionId: "earlier-launch-recorded", errorCount: 0, viewCount: 1,
                                             actionCount: 0, hasRecording: true)
        let notRecorded = SessionSnapshotRecord(sessionId: "earlier-launch-plain", errorCount: 0, viewCount: 1,
                                                actionCount: 0, hasRecording: false)
        let (rum, uploader) = try start(sm: SessionManager(snapshotStore: .relaunched(after: recorded)))
        XCTAssertEqual(try exportedHasRecording(recorded.sessionId, rum, uploader), true)
        rum.shutdown()

        let (other, otherUploader) = try start(sm: SessionManager(snapshotStore: .relaunched(after: notRecorded)))
        XCTAssertEqual(try exportedHasRecording(notRecorded.sessionId, other, otherUploader), false,
                       "the flag comes from the record, not from any earlier launch")
    }

    /// GUARD. The flag RecordingStarted sets reaches this launch's persisted record, which a later launch reads.
    func testRecordingStarted_isPersistedForALaterLaunch() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let (rum, _) = try start(sm: SessionManager(snapshotStore: .temporary(directory: directory, launchId: "recording-launch")))
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()
        rum.flush()
        try XCTUnwrap(rum.coralogixExporter).sessionRecorder.waitForPendingWrites()

        let later = SessionSnapshotStore.temporary(directory: directory, launchId: "later-launch")
        XCTAssertEqual(later.record(for: sessionId)?.hasRecording, true)
    }

    /// RED-now. A late RecordingStarted for the previous session — its first upload landed after the
    /// rotation — is persisted with that session's record, so a later launch reads it as recorded.
    /// The live session's persisted record stays as it was.
    func testLateRecordingStarted_forThePreviousSession_isPersistedForALaterLaunch() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let (rum, _) = try start(sm: SessionManager(snapshotStore: .temporary(directory: directory,
                                                                             launchId: "late-recording-launch")))
        let first = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        rum.createNewSession()
        let second = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertNotEqual(first, second, "fixture: rotated")

        CoralogixRum.publish(.recordingStarted(sessionId: first))
        CoralogixRum.drainBus()
        flushAndWait(rum)
        try XCTUnwrap(rum.coralogixExporter).sessionRecorder.waitForPendingWrites()

        let later = SessionSnapshotStore.temporary(directory: directory, launchId: "later-launch")
        XCTAssertEqual(later.record(for: first)?.hasRecording, true, "the previous session's late recording reached disk")
        XCTAssertEqual(later.record(for: second)?.hasRecording, false, "the live session has not recorded")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files, ["late-recording-launch.json"], "one file per launch")
    }

    /// RED-now. After a relaunch, RecordingStarted for the session the previous launch ended in
    /// (`SessionManager.lastLaunchSession`, read from the persisted session metadata) is accepted,
    /// as Android accepts it: until this launch first rotates, that session is RUM's previous one.
    func testRecordingStarted_forTheLastLaunchsSession_isAccepted() throws {
        let lastLaunch = "last-launch-" + UUID().uuidString.lowercased()
        let sm = Self.sessionManager()
        sm.lastLaunchSession = LastLaunchSession(sessionId: lastLaunch,
                                                 creationDate: Date().addingTimeInterval(-600).timeIntervalSince1970,
                                                 sampledIn: true)
        let (rum, uploader) = try start(sm: sm)
        let current = try XCTUnwrap(sm.currentSessionId)
        XCTAssertNotEqual(current, lastLaunch, "fixture: a new launch's session")

        CoralogixRum.publish(.recordingStarted(sessionId: lastLaunch))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(lastLaunch, rum, uploader), true, "the last launch's session recorded")
        XCTAssertEqual(try exportedHasRecording(current, rum, uploader), false, "the current session has not")
    }

    /// GUARD (bounds the acceptance above). Once this launch has rotated, the last launch's session
    /// is two sessions back: its RecordingStarted is dropped, while this launch's first session is accepted.
    func testRecordingStarted_forTheLastLaunchsSession_afterThisLaunchRotated_isDropped() throws {
        let lastLaunch = "last-launch-" + UUID().uuidString.lowercased()
        let sm = Self.sessionManager()
        sm.lastLaunchSession = LastLaunchSession(sessionId: lastLaunch,
                                                 creationDate: Date().addingTimeInterval(-600).timeIntervalSince1970,
                                                 sampledIn: true)
        let (rum, uploader) = try start(sm: sm)
        let first = try XCTUnwrap(sm.currentSessionId)
        rum.createNewSession()

        CoralogixRum.publish(.recordingStarted(sessionId: lastLaunch))
        CoralogixRum.publish(.recordingStarted(sessionId: first))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(lastLaunch, rum, uploader), false, "two sessions back")
        XCTAssertEqual(try exportedHasRecording(first, rum, uploader), true, "this launch's previous session")
    }

    /// RED-now. RUM keeps the flag for its current and previous session. A RecordingStarted for the last
    /// launch's session, accepted before this launch rotates, must not push this launch's own session C
    /// out of that memory: after rotating to D and recording D, C — now the previous session — still reports it.
    func testRecordingStarted_forTheLastLaunchsSession_doesNotEvictThisLaunchsPreviousSession() throws {
        let lastLaunch = "last-launch-" + UUID().uuidString.lowercased()
        let sm = Self.sessionManager()
        sm.lastLaunchSession = LastLaunchSession(sessionId: lastLaunch,
                                                 creationDate: Date().addingTimeInterval(-600).timeIntervalSince1970,
                                                 sampledIn: true)
        let (rum, uploader) = try start(sm: sm)
        let c = try XCTUnwrap(sm.currentSessionId)

        CoralogixRum.publish(.recordingStarted(sessionId: c))
        CoralogixRum.publish(.recordingStarted(sessionId: lastLaunch))
        CoralogixRum.drainBus()
        XCTAssertEqual(try exportedHasRecording(lastLaunch, rum, uploader), true, "fixture: the last launch's session accepted")

        rum.createNewSession()
        let d = try XCTUnwrap(sm.currentSessionId)
        XCTAssertNotEqual(c, d, "fixture: rotated")
        CoralogixRum.publish(.recordingStarted(sessionId: d))
        CoralogixRum.drainBus()

        XCTAssertEqual(try exportedHasRecording(c, rum, uploader), true, "the previous session keeps its flag")
        XCTAssertEqual(try exportedHasRecording(d, rum, uploader), true, "the current session")
    }

    /// RED-now. The final record of the session a rotation ends describes that session only. A
    /// RecordingStarted for the NEW session, handled after the rotation released the session lock but
    /// before the ended session's final record is built, must not mark the ended session recorded.
    ///
    /// Seam: the exporter's own `sessionEndedCallback` (fired after the unlock, before
    /// `recordEndedSession`) is wrapped so the message is delivered through the bus in exactly that window.
    func testRecordingStarted_forTheNewSession_inTheRotationWindow_doesNotMarkTheEndedSession() throws {
        let sm = SessionManager(snapshotStore: .temporary(launchId: "rotation-window-launch"))
        let (rum, uploader) = try start(sm: sm)
        let a = try XCTUnwrap(sm.currentSessionId)
        let exporterEnded = try XCTUnwrap(sm.sessionEndedCallback, "fixture: the exporter's callback is installed")
        var deliveredIn: String?
        sm.sessionEndedCallback = { [weak sm] in
            if let b = sm?.currentSessionId {
                deliveredIn = b
                CoralogixRum.publish(.recordingStarted(sessionId: b))
                CoralogixRum.drainBus()
            }
            exporterEnded()
        }

        rum.createNewSession()
        sm.sessionEndedCallback = exporterEnded
        let b = try XCTUnwrap(sm.currentSessionId)
        XCTAssertNotEqual(a, b, "fixture: rotated")
        XCTAssertEqual(deliveredIn, b, "fixture: RecordingStarted(B) was handled inside the window")
        flushAndWait(rum)
        try XCTUnwrap(rum.coralogixExporter).sessionRecorder.waitForPendingWrites()

        XCTAssertEqual(sm.snapshotStore.record(for: a)?.hasRecording, false, "A was never recorded")
        XCTAssertEqual(sm.snapshotStore.record(for: b)?.hasRecording, true, "B was")
        XCTAssertEqual(try exportedHasRecording(a, rum, uploader), false, "events of A report no recording")
        XCTAssertEqual(try exportedHasRecording(b, rum, uploader), true, "events of B do")
    }

    /// RED-now. The session snapshot reports the recording too (an error always carries a snapshot).
    func testSnapshot_reportsHasRecording() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        CoralogixRum.publish(.recordingStarted(sessionId: sessionId))
        CoralogixRum.drainBus()

        rum.reportError(message: "snapshot-after-recording") // an error-severity log
        let error = try awaitEvent(rum, uploader, "error log") { Self.logMessage(of: $0) == "snapshot-after-recording" }
        let snapshot = try XCTUnwrap(error[Keys.snapshotContext.rawValue] as? [String: Any], "an error carries a snapshot")
        XCTAssertEqual(snapshot[Keys.hasRecording.rawValue] as? Bool, true)
    }

    // MARK: - ScreenshotTaken

    /// RED-now. One screenshot event: the message's id and time, the message's session, isManual true, no page.
    func testScreenshotTaken_exportsOneScreenshotEvent() throws {
        let sm = Self.sessionManager()
        Self.backdate(sm, seconds: 30)
        let (rum, uploader) = try start(sm: sm)
        let sessionId = try XCTUnwrap(sm.currentSessionId)
        let timestamp = Self.nowMs() - 5_000 // distinct from the handling time

        CoralogixRum.publish(.screenshotTaken(screenshotId: "shot-1", sessionId: sessionId, timestamp: timestamp))
        CoralogixRum.drainBus()

        let event = try awaitEvent(rum, uploader, "screenshot") { Self.screenshotId(of: $0) == "shot-1" }
        XCTAssertEqual(Self.type(of: event), "screenshot")
        XCTAssertEqual(Self.sessionId(of: event), sessionId)
        let eventTime = try XCTUnwrap(event[Keys.timestamp.rawValue] as? Int)
        XCTAssertEqual(Double(eventTime), Double(timestamp), accuracy: 1, "the message's timestamp is the event time")
        let context = try XCTUnwrap(event[Keys.screenshotContext.rawValue] as? [String: Any])
        let segment = try XCTUnwrap(context[Keys.segmentTimestamp.rawValue] as? Int)
        XCTAssertEqual(Double(segment), Double(timestamp), accuracy: 1)
        XCTAssertEqual(context[Keys.isManual.rawValue] as? Bool, true, "isManual is always true")
        XCTAssertNil(context["page"], "no page is sent")

        rum.flush()
        XCTAssertEqual(screenshots(uploader).filter { Self.screenshotId(of: $0) == "shot-1" }.count, 1, "exactly one")
    }

    /// A screenshot carries no view, neither the current one nor the view of a previous session.
    func testScreenshotTaken_carriesNoView_currentOrPreviousSession() throws {
        let sm = Self.sessionManager()
        Self.backdate(sm, seconds: 30)
        let (rum, uploader) = try start(sm: sm)
        rum.viewManager.set(cxView: CXView(state: .notifyOnAppear, name: "Home"))
        XCTAssertEqual(rum.viewManager.getViewNumber(), 0, "fixture: a view is showing")
        let first = try XCTUnwrap(sm.currentSessionId)
        rum.createNewSession()
        let second = try XCTUnwrap(sm.currentSessionId)

        CoralogixRum.publish(.screenshotTaken(screenshotId: "prev-view", sessionId: first, timestamp: Self.nowMs() - 3_000))
        CoralogixRum.publish(.screenshotTaken(screenshotId: "cur-view", sessionId: second, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        for id in ["prev-view", "cur-view"] {
            let event = try awaitEvent(rum, uploader, id) { Self.screenshotId(of: $0) == id }
            XCTAssertNil(event[Keys.viewContext.rawValue], "\(id): no view_context")
            XCTAssertNil(event[Keys.viewNumber.rawValue], "\(id): no view_number")
        }
    }

    /// RED-now. A screenshot of the previous session is exported under that session, with its own time; one
    /// naming neither the current nor the previous session exports nothing.
    func testScreenshotTaken_previousSession_isExportedUnderIt_foreignIsDropped() throws {
        let sm = Self.sessionManager()
        Self.backdate(sm, seconds: 30) // an event is never dated before its session starts
        let (rum, uploader) = try start(sm: sm)
        let first = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        rum.createNewSession()
        let second = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertNotEqual(first, second, "fixture: rotated")
        let previousTime = Self.nowMs() - 7_000

        CoralogixRum.publish(.screenshotTaken(screenshotId: "foreign", sessionId: "not-a-rum-session", timestamp: Self.nowMs()))
        CoralogixRum.publish(.screenshotTaken(screenshotId: "previous", sessionId: first, timestamp: previousTime))
        CoralogixRum.publish(.screenshotTaken(screenshotId: "current", sessionId: second, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        let previous = try awaitEvent(rum, uploader, "previous-session screenshot") { Self.screenshotId(of: $0) == "previous" }
        XCTAssertEqual(Self.sessionId(of: previous), first, "exported under the message's session")
        let eventTime = try XCTUnwrap(previous[Keys.timestamp.rawValue] as? Int)
        XCTAssertEqual(Double(eventTime), Double(previousTime), accuracy: 1)
        let context = try XCTUnwrap(previous[Keys.screenshotContext.rawValue] as? [String: Any])
        XCTAssertEqual(context[Keys.isManual.rawValue] as? Bool, true)
        let current = try awaitEvent(rum, uploader, "current screenshot") { Self.screenshotId(of: $0) == "current" }
        XCTAssertEqual(Self.sessionId(of: current), second)
        XCTAssertFalse(screenshots(uploader).contains { Self.screenshotId(of: $0) == "foreign" })
    }

    /// RED-now. RUM's own read rotates a session past max age; the expired session is then the previous one,
    /// so its screenshot is still exported under it.
    func testScreenshotTaken_forASessionPastMaxAge_isExportedUnderThatSession() throws {
        let sm = Self.sessionManager()
        let (rum, uploader) = try start(sm: sm)
        let expired = try XCTUnwrap(sm.currentSessionId)
        Self.backdate(sm, seconds: 3601)

        CoralogixRum.publish(.screenshotTaken(screenshotId: "expired", sessionId: expired, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()
        let current = try XCTUnwrap(rum.getSessionId, "RUM's own read rotates")
        XCTAssertNotEqual(current, expired, "fixture: rotated past max age")

        let event = try awaitEvent(rum, uploader, "expired-session screenshot") { Self.screenshotId(of: $0) == "expired" }
        XCTAssertEqual(Self.sessionId(of: event), expired)
    }

    /// RED-now. The previous session's sampling decides: kept previous session, sampled-out current one → the
    /// previous screenshot is exported; sampled-out previous session, kept current one → it is dropped.
    func testScreenshotTaken_previousSession_followsThatSessionsSampling() throws {
        let sm = Self.sessionManager()
        let (rum, uploader) = try start(sm: sm)
        let kept = try XCTUnwrap(sm.currentSessionId)
        sm.samplingRoller = { false }
        rum.createNewSession()
        let sampledOut = try XCTUnwrap(sm.currentSessionId)
        XCTAssertEqual(sm.isSessionSampledIn, false, "fixture: the current session is sampled out")

        CoralogixRum.publish(.screenshotTaken(screenshotId: "of-kept", sessionId: kept, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()
        let event = try awaitEvent(rum, uploader, "kept previous session's screenshot") { Self.screenshotId(of: $0) == "of-kept" }
        XCTAssertEqual(Self.sessionId(of: event), kept)

        sm.samplingRoller = { true }
        rum.createNewSession()
        let current = try XCTUnwrap(sm.currentSessionId)
        XCTAssertEqual(sm.isSessionSampledIn, true, "fixture: the current session is kept")
        CoralogixRum.publish(.screenshotTaken(screenshotId: "of-sampled-out", sessionId: sampledOut, timestamp: Self.nowMs()))
        CoralogixRum.publish(.screenshotTaken(screenshotId: "marker", sessionId: current, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()
        _ = try awaitEvent(rum, uploader, "marker screenshot") { Self.screenshotId(of: $0) == "marker" }
        XCTAssertFalse(screenshots(uploader).contains { Self.screenshotId(of: $0) == "of-sampled-out" },
                       "the previous session was sampled out")
    }

    /// RED-now. The screenshot event goes through the normal pipeline: beforeSend sees it.
    func testScreenshotTaken_beforeSendSeesIt() throws {
        let seen = Seen()
        var options = Self.options()
        options.beforeSend = { cxRum in seen.add(cxRum); return cxRum }
        let (rum, uploader) = try start(options)
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        CoralogixRum.publish(.screenshotTaken(screenshotId: "seen", sessionId: sessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()

        _ = try awaitEvent(rum, uploader, "screenshot") { Self.screenshotId(of: $0) == "seen" }
        XCTAssertTrue(seen.all.contains { Self.screenshotId(of: $0) == "seen" }, "beforeSend did not see the screenshot")
    }

    /// GUARD. Sampling applies: in a sampled-out session (logs excluded from sampling) the log goes, the screenshot does not.
    func testScreenshotTaken_sampledOutSession_isNotExported() throws {
        let (rum, uploader) = try start(makeSamplingOptions(sampleRate: 0, exclude: [.logs]))
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        XCTAssertEqual(rum.sessionManager?.isSessionSampledIn, false, "fixture: sampled out")

        CoralogixRum.publish(.screenshotTaken(screenshotId: "sampled-out", sessionId: sessionId, timestamp: Self.nowMs()))
        CoralogixRum.drainBus()
        rum.log(severity: .info, message: "marker-after-screenshot")

        _ = try awaitEvent(rum, uploader, "marker log") { Self.logMessage(of: $0) == "marker-after-screenshot" }
        XCTAssertFalse(screenshots(uploader).contains { Self.screenshotId(of: $0) == "sampled-out" })
    }

    /// RED-now. A stored span that still carries a page decodes, and the context sends no page.
    func testScreenshotContext_storedPage_isIgnored() {
        let span = MockSpanData(attributes: [Keys.screenshotId.rawValue: AttributeValue("stored"),
                                             "page": AttributeValue("4")],
                                startTime: Date(timeIntervalSince1970: 1_700_000_000))
        let context = ScreenshotContext(otel: span)
        XCTAssertTrue(context.isValid())
        let dict = context.getDictionary()
        XCTAssertEqual(dict[Keys.screenshotId.rawValue] as? String, "stored")
        XCTAssertNil(dict["page"])
    }

    // MARK: - ReplaySettings

    /// RED-now. ReplaySettings is one internal event `session_replay_init` carrying the settings object as sent;
    /// beforeSend sees it as it sees the init event.
    func testReplaySettings_exportsOneSessionReplayInitEvent_seenByBeforeSend() throws {
        let seen = Seen()
        var options = Self.options()
        options.beforeSend = { cxRum in seen.add(cxRum); return cxRum }
        let (rum, uploader) = try start(options)

        CoralogixRum.publish(.replaySettings(settings: Self.settings))
        CoralogixRum.drainBus()

        let event = try awaitEvent(rum, uploader, "session_replay_init") { Self.internalEventName(of: $0) == "session_replay_init" }
        XCTAssertEqual(Self.type(of: event), CoralogixEventType.internalKey.rawValue)
        let internalContext = try XCTUnwrap(event[Keys.internalContext.rawValue] as? [String: Any])
        let data = try XCTUnwrap(internalContext[Keys.data.rawValue] as? [String: Any])
        XCTAssertEqual(Set(data.keys), ["sampleRate", "textPrivacy", "imagePrivacy", "touchPrivacy", "maskTagResolved", "sdkVersion"])
        XCTAssertEqual((data["sampleRate"] as? NSNumber)?.intValue, 100)
        XCTAssertEqual(data["textPrivacy"] as? String, "sensitive-inputs-only")
        XCTAssertEqual(data["imagePrivacy"] as? String, "mask-none")
        XCTAssertEqual(data["touchPrivacy"] as? String, "show")
        XCTAssertEqual(data["maskTagResolved"] as? Bool, true)
        XCTAssertEqual(data["sdkVersion"] as? String, "1.0.0")

        rum.flush()
        XCTAssertEqual(uploader.cxRumPayloads().filter { Self.internalEventName(of: $0) == "session_replay_init" }.count, 1)
        let seenNames = seen.all.compactMap(Self.internalEventName(of:))
        XCTAssertTrue(seenNames.contains("init"), "fixture: beforeSend sees the init event: \(seenNames)")
        XCTAssertTrue(seenNames.contains("session_replay_init"), "\(seenNames)")
    }

    /// In a sampled-out session with something excluded, the replay settings go out like the SDK's own init.
    func testReplaySettings_sampledOutSession_withExclusion_isSent() throws {
        let (rum, uploader) = try start(makeSamplingOptions(sampleRate: 0, exclude: [.errors]))
        XCTAssertEqual(rum.sessionManager?.isSessionSampledIn, false, "fixture: sampled out")

        CoralogixRum.publish(.replaySettings(settings: Self.settings))
        CoralogixRum.drainBus()

        _ = try awaitEvent(rum, uploader, "session_replay_init") { Self.internalEventName(of: $0) == "session_replay_init" }
    }

    /// In a sampled-out session with nothing excluded, nothing goes out: not init, not the replay settings.
    func testReplaySettings_sampledOutSession_nothingExcluded_isNotSent() throws {
        let (rum, uploader) = try start(makeSamplingOptions(sampleRate: 0, exclude: []))
        XCTAssertEqual(rum.sessionManager?.isSessionSampledIn, false, "fixture: sampled out")

        CoralogixRum.publish(.replaySettings(settings: Self.settings))
        CoralogixRum.drainBus()
        flushAndWait(rum)

        XCTAssertEqual(uploader.cxRumPayloads().compactMap(Self.internalEventName(of:)), [])
    }

    // MARK: - RecordingStateChanged (the recording log)

    /// RED-now. Each recording start or stop is one internal event, severity info, matching the browser's
    /// `{"event":"recording-start","data":"<reason>"}`: `data` is the bare reason string.
    func testRecordingStateChanged_logsOneInternalEventPerChange_browserShape() throws {
        let (rum, uploader) = try start()
        let sessionId = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        let changes: [(RumBusRecordingState, String, String)] = [
            (.start, "auto-start", "recording-start"), (.start, "api", "recording-start"),
            (.start, "new-session", "recording-start"),
            (.stop, "api", "recording-stop"), (.stop, "recording-upload-failed", "recording-stop"),
        ]

        changes.forEach { CoralogixRum.publish(.recordingStateChanged(sessionId: sessionId, state: $0.0, reason: $0.1)) }
        CoralogixRum.drainBus()

        _ = try awaitEvent(rum, uploader, "last recording event") { Self.internalData(of: $0) as? String == "recording-upload-failed" }
        rum.flush()
        let logged = uploader.cxRumPayloads().filter { ["recording-start", "recording-stop"].contains(Self.internalEventName(of: $0)) }
        XCTAssertEqual(logged.count, changes.count, "one event per change")
        for (state, reason, name) in changes {
            let event = try XCTUnwrap(logged.first { Self.internalEventName(of: $0) == name && Self.internalData(of: $0) as? String == reason },
                                      "\(state) \(reason)")
            XCTAssertEqual(Self.type(of: event), CoralogixEventType.internalKey.rawValue)
            XCTAssertEqual((event[Keys.eventContext.rawValue] as? [String: Any])?[Keys.severity.rawValue] as? Int,
                           CoralogixLogSeverity.info.rawValue)
            XCTAssertEqual(Self.sessionId(of: event), sessionId)
        }
    }

    /// RED-now. The event is logged under RUM's current session when the message arrives, whatever session the
    /// message names (as the browser does).
    func testRecordingStateChanged_isLoggedUnderTheCurrentSession_ignoringTheMessagesSession() throws {
        let (rum, uploader) = try start()
        let first = try XCTUnwrap(rum.sessionManager?.currentSessionId)
        rum.createNewSession()
        let current = try XCTUnwrap(rum.sessionManager?.currentSessionId)

        CoralogixRum.publish(.recordingStateChanged(sessionId: first, state: .stop, reason: "api"))
        CoralogixRum.publish(.recordingStateChanged(sessionId: "not-a-rum-session", state: .start, reason: "new-session"))
        CoralogixRum.drainBus()

        let stop = try awaitEvent(rum, uploader, "recording-stop") { Self.internalEventName(of: $0) == "recording-stop" }
        let start = try awaitEvent(rum, uploader, "recording-start") { Self.internalEventName(of: $0) == "recording-start" }
        XCTAssertEqual(Self.sessionId(of: stop), current)
        XCTAssertEqual(Self.sessionId(of: start), current)
    }

    /// GUARD. The startup event is still `init` with the init data, not replaced by the settings path.
    func testInitEvent_keepsItsNameAndData() throws {
        let (rum, uploader) = try start()
        let event = try awaitEvent(rum, uploader, "init") { Self.internalEventName(of: $0) == "init" }
        let data = (event[Keys.internalContext.rawValue] as? [String: Any])?[Keys.data.rawValue] as? [String: Any]
        XCTAssertEqual(data?[Keys.application.rawValue] as? String, "TestApp")
    }

    // MARK: - Deadlock

    /// GUARD. Handling replay's messages while the app rotates sessions never deadlocks the bus.
    func testHandlingWhileRumRotates_doesNotDeadlock() throws {
        let (rum, _) = try start()
        let done = expectation(description: "rotations")
        DispatchQueue.global().async {
            for _ in 0..<50 { rum.createNewSession() }
            done.fulfill()
        }
        for index in 0..<50 {
            let id = rum.sessionManager?.currentSessionId ?? ""
            CoralogixRum.publish(.recordingStarted(sessionId: id))
            CoralogixRum.publish(.screenshotTaken(screenshotId: "spin-\(index)", sessionId: id, timestamp: Self.nowMs()))
        }
        wait(for: [done], timeout: 10)
        let drained = expectation(description: "bus drained")
        DispatchQueue.global().async {
            CoralogixRum.drainBus()
            drained.fulfill()
        }
        wait(for: [drained], timeout: 10) // a deadlocked bus queue never drains
    }

    // MARK: - Mask tag

    /// RED-now. The tag RUM announces resolves by name to the same mark the property reads, both ways.
    func testMaskTag_resolvesByName_toTheCxMaskProperty() throws {
        let (_, _) = try start()
        let rec = Recorded()
        subscriptions.append(CoralogixRum.subscribe { rec.add($0) })
        CoralogixRum.drainBus()
        guard case let .currentState(_, _, _, _, tag, _, _, _, _, _)? = rec.messages.first else {
            return XCTFail("expected CurrentState, got \(rec.messages)")
        }
        XCTAssertEqual(tag, RumBus.maskTag)
        XCTAssertEqual(tag, "cxMask")

        let view = UIView()
        guard Self.resolvesByName(view, tag) else { return } // value(forKey:) on an unknown key raises
        XCTAssertEqual(view.value(forKey: tag) as? Bool, false)
        view.cxMask = true
        XCTAssertEqual(view.value(forKey: tag) as? Bool, true, "property -> name")

        let other = UIView()
        other.setValue(true, forKey: tag)
        XCTAssertTrue(other.cxMask, "name -> property")
        other.setValue(false, forKey: tag)
        XCTAssertFalse(other.cxMask)
    }

    /// RED-now. A mark set by name is inherited and drives tap masking and the mask geometry.
    func testMaskSetByName_isInheritedAndMasksTaps() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        window.isHidden = false
        let parent = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let child = UILabel(frame: CGRect(x: 10, y: 10, width: 50, height: 20))
        child.text = "1234"
        parent.addSubview(child)
        window.addSubview(parent)
        guard Self.resolvesByName(parent, RumBus.maskTag) else { return }

        parent.setValue(true, forKey: RumBus.maskTag)

        XCTAssertTrue(child.isInsideMaskedSubtree)
        let tap = TapDataExtractor.extract(from: TouchEvent(view: child, location: .zero, eventType: .click, scrollDirection: nil))
        XCTAssertEqual(tap[Keys.isMaskedElement.rawValue] as? Bool, true)
        let rects = try XCTUnwrap(UIView.deliberateMaskRects(in: [window]))
        XCTAssertTrue(rects.contains { $0.contains(CGPoint(x: 50, y: 50)) }, "\(rects)")
    }

    /// GUARD. The property and SwiftUI-free path keep working as before (no name involved).
    func testCxMaskProperty_unchanged() {
        let parent = UIView()
        let child = UIView()
        parent.addSubview(child)
        XCTAssertFalse(child.isInsideMaskedSubtree)
        parent.cxMask = true
        XCTAssertTrue(parent.cxMask)
        XCTAssertTrue(child.isInsideMaskedSubtree)
    }

    // MARK: - Helpers

    private func start(_ options: CoralogixExporterOptions = ReplayMessagesTests.options(),
                       sm: SessionManager = ReplayMessagesTests.sessionManager()) throws -> (CoralogixRum, CapturingSpanUploader) {
        let rum = CoralogixRum(options: options, sessionManager: sm)
        rums.append(rum)
        let uploader = CapturingSpanUploader()
        try XCTUnwrap(rum.coralogixExporter).spanUploader = uploader
        return (rum, uploader)
    }

    /// Returns once the flush has exported what was pending, so a later export counts only its own event.
    private func flushAndWait(_ rum: CoralogixRum) {
        let flushed = expectation(description: "flushed")
        rum.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 10)
    }

    /// Exports one event stamped with `sessionId` through RUM's own exporter and returns its hasRecording.
    private func exportedHasRecording(_ sessionId: String, _ rum: CoralogixRum, _ uploader: CapturingSpanUploader,
                                      file: StaticString = #filePath, line: UInt = #line) throws -> Bool? {
        let before = uploader.cxRumPayloads().count
        let span = makeSamplingSpan(eventType: .log, extraAttributes: [Keys.sessionId.rawValue: AttributeValue(sessionId)])
        _ = try XCTUnwrap(rum.coralogixExporter, file: file, line: line).export(spans: [span], explicitTimeout: nil)
        let payloads = uploader.cxRumPayloads()
        XCTAssertEqual(payloads.count, before + 1, "fixture: the event was exported", file: file, line: line)
        let event = try XCTUnwrap(payloads.last, file: file, line: line)
        XCTAssertEqual(Self.sessionId(of: event), sessionId, "fixture: the event's own session", file: file, line: line)
        return Self.hasRecording(of: event)
    }

    private func awaitEvent(_ rum: CoralogixRum, _ uploader: CapturingSpanUploader, _ description: String,
                            where match: @escaping ([String: Any]) -> Bool) throws -> [String: Any] {
        var hit: [String: Any]?
        let found = expectation(for: NSPredicate { _, _ in
            rum.flush()
            hit = uploader.cxRumPayloads().first(where: match)
            return hit != nil
        }, evaluatedWith: nil)
        wait(for: [found], timeout: 10)
        return try XCTUnwrap(hit, description)
    }

    private func screenshots(_ uploader: CapturingSpanUploader) -> [[String: Any]] {
        uploader.cxRumPayloads().filter { Self.type(of: $0) == CoralogixEventType.screenshot.rawValue }
    }

    private static func resolvesByName(_ view: UIView, _ tag: String,
                                       file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let getter = view.responds(to: NSSelectorFromString(tag))
        let setter = view.responds(to: NSSelectorFromString("set\(tag.prefix(1).uppercased())\(tag.dropFirst()):"))
        XCTAssertTrue(getter, "'\(tag)' does not resolve by name", file: file, line: line)
        XCTAssertTrue(setter, "'\(tag)' has no setter by name", file: file, line: line)
        return getter && setter
    }

    private static func type(of event: [String: Any]) -> String? {
        (event[Keys.eventContext.rawValue] as? [String: Any])?[Keys.type.rawValue] as? String
    }

    private static func screenshotId(of event: [String: Any]) -> String? {
        (event[Keys.screenshotContext.rawValue] as? [String: Any])?[Keys.screenshotId.rawValue] as? String
    }

    private static func sessionId(of event: [String: Any]) -> String? {
        (event[Keys.sessionContext.rawValue] as? [String: Any])?[Keys.sessionId.rawValue] as? String
    }

    private static func hasRecording(of event: [String: Any]) -> Bool? {
        (event[Keys.sessionContext.rawValue] as? [String: Any])?[Keys.hasRecording.rawValue] as? Bool
    }

    private static func logMessage(of event: [String: Any]) -> String? {
        (event[Keys.logContext.rawValue] as? [String: Any])?[Keys.message.rawValue] as? String
    }

    private static func internalEventName(of event: [String: Any]) -> String? {
        (event[Keys.internalContext.rawValue] as? [String: Any])?[Keys.event.rawValue] as? String
    }

    private static func internalData(of event: [String: Any]) -> Any? {
        (event[Keys.internalContext.rawValue] as? [String: Any])?[Keys.data.rawValue]
    }

    /// The settings replay sends, in the pinned spelling.
    static let settings: [String: RumBusScalar] = [
        "sampleRate": .number(100), "textPrivacy": .string("sensitive-inputs-only"), "imagePrivacy": .string("mask-none"),
        "touchPrivacy": .string("show"), "maskTagResolved": .bool(true), "sdkVersion": .string("1.0.0"),
    ]

    static func options() -> CoralogixExporterOptions {
        makeSamplingOptions(sampleRate: 100, exclude: [])
    }

    static func sessionManager() -> SessionManager {
        SessionManager(snapshotStore: SessionSnapshotStore())
    }

    private static func backdate(_ sm: SessionManager, seconds: TimeInterval) {
        guard var metadata = sm.sessionMetadata else { return XCTFail("no session") }
        metadata.sessionCreationDate = Date().addingTimeInterval(-seconds).timeIntervalSince1970
        sm.sessionMetadata = metadata
    }

    private static func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
}

// MARK: - Internal header

final class ReplayInternalHeaderTests: XCTestCase {

    private var rum: CoralogixRum?
    private let captured = SpanBox()

    override func setUp() {
        super.setUp()
        CoralogixRum.isInitialized = false
        URLProtocol.registerClass(InternalHeaderStubProtocol.self)
        let box = captured
        CoralogixExporter.testExportCallback = { box.add($0) }
        rum = CoralogixRum(options: CoralogixExporterOptions(coralogixDomain: .EU2, environment: "test",
                                                             application: "HeaderTest", version: "1.0",
                                                             publicKey: "test-key", instrumentations: [.network: true]))
    }

    override func tearDown() {
        rum?.shutdown()
        rum = nil
        CoralogixRum.isInitialized = false
        CoralogixExporter.testExportCallback = nil
        URLProtocol.unregisterClass(InternalHeaderStubProtocol.self)
        super.tearDown()
    }

    /// RED-now. A URLSession request carrying the internal header (any name case) produces no network span; one
    /// without it still does.
    func testURLSession_internalHeader_isNotInstrumented() throws {
        let base = "\(InternalHeaderStubProtocol.scheme)://replay.test"
        perform("\(base)/internal-canonical", headers: ["X-Coralogix-Internal": "1"])
        perform("\(base)/internal-lower", headers: ["x-coralogix-internal": "1"])
        perform("\(base)/internal-upper", headers: ["X-CORALOGIX-INTERNAL": "1"])
        perform("\(base)/plain")

        awaitNetworkSpan(urlContains: "/plain")
        XCTAssertEqual(networkUrls().filter { $0.contains("/internal-") }, [], "an internal request was instrumented")
    }

    /// RED-now. A hybrid-reported request whose headers carry the internal header (any name case) produces no
    /// network span; one without it still does.
    func testHybridRequest_internalHeader_isNotInstrumented() throws {
        let rum = try XCTUnwrap(rum)
        let base = "https://hybrid.replay.test"
        for (path, name) in [("internal-canonical", "X-Coralogix-Internal"), ("internal-lower", "x-coralogix-internal"),
                             ("internal-upper", "X-CORALOGIX-INTERNAL")] {
            rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/\(path)", headers: [name: "1"]))
        }
        rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/plain", headers: ["Accept": "*/*"]))

        awaitNetworkSpan(urlContains: "hybrid.replay.test/plain")
        XCTAssertEqual(networkUrls().filter { $0.contains("/internal-") }, [], "an internal request was instrumented")
    }

    /// RED-now. Hybrid headers sent as a JSON string: carrying the internal header (any name case) gives no span; one
    /// without it, and one that does not parse (treated as no header), still give a span.
    func testHybridRequest_internalHeaderInJsonString_isNotInstrumented() throws {
        let rum = try XCTUnwrap(rum)
        let base = "https://hybrid-string.replay.test"
        for (path, name) in [("internal-canonical", "X-Coralogix-Internal"), ("internal-lower", "x-coralogix-internal"),
                             ("internal-upper", "X-CORALOGIX-INTERNAL")] {
            rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/\(path)",
                                                                 rawHeaders: #"{"Accept":"*/*","\#(name)":"1"}"#))
        }
        rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/internal-spaced",
                                                             rawHeaders: #"{ "X-Coralogix-Internal": "1" }"#))
        rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/unparsable",
                                                             rawHeaders: "X-Coralogix-Internal: 1 {not json"))
        // Carries the quoted pair but does not parse: a substring match would wrongly drop it.
        rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/unparsable-pair",
                                                             rawHeaders: #"{"X-Coralogix-Internal":"1""#))
        rum.setNetworkRequestContext(dictionary: Self.hybrid(url: "\(base)/plain", rawHeaders: #"{"Accept":"*/*"}"#))

        awaitNetworkSpan(urlContains: "hybrid-string.replay.test/plain")
        let urls = networkUrls()
        XCTAssertEqual(urls.filter { $0.contains("/internal-") }, [], "an internal request was instrumented")
        for path in ["unparsable", "unparsable-pair"] {
            XCTAssertTrue(urls.contains { $0.hasSuffix("hybrid-string.replay.test/\(path)") },
                          "a header string that does not parse carries no internal header (\(path)): \(urls)")
        }
    }

    private func perform(_ url: String, headers: [String: String] = [:]) {
        var request = URLRequest(url: URL(string: url)!)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let done = expectation(description: url)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 5)
    }

    private func networkUrls() -> [String] {
        captured.all.compactMap { span in
            guard span.attributes[Keys.eventType.rawValue]?.description == CoralogixEventType.networkRequest.rawValue else {
                return nil
            }
            return span.attributes[SemanticAttributes.httpUrl.rawValue]?.description
        }
    }

    private func awaitNetworkSpan(urlContains: String) {
        let rum = rum
        let found = expectation(for: NSPredicate { [weak self] _, _ in
            rum?.flush()
            return self?.networkUrls().contains { $0.contains(urlContains) } ?? false
        }, evaluatedWith: nil)
        wait(for: [found], timeout: 10)
    }

    private static func hybrid(url: String, headers: [String: String]) -> [String: Any] {
        [Keys.url.rawValue: url, Keys.host.rawValue: "hybrid.replay.test", Keys.method.rawValue: "POST",
         Keys.statusCode.rawValue: 200, Keys.schema.rawValue: "https", Keys.requestHeaders.rawValue: headers]
    }

    /// The headers as some bridges send them: one JSON string.
    private static func hybrid(url: String, rawHeaders: String) -> [String: Any] {
        [Keys.url.rawValue: url, Keys.host.rawValue: "hybrid-string.replay.test", Keys.method.rawValue: "POST",
         Keys.statusCode.rawValue: 200, Keys.schema.rawValue: "https", Keys.requestHeaders.rawValue: rawHeaders]
    }
}

private final class InternalHeaderStubProtocol: URLProtocol {
    static let scheme = "replayheadertest"
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == scheme }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SpanBox: @unchecked Sendable {
    private let lock = NSLock()
    private var spans: [SpanData] = []
    func add(_ more: [SpanData]) { lock.lock(); spans.append(contentsOf: more); lock.unlock() }
    var all: [SpanData] { lock.lock(); defer { lock.unlock() }; return spans }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [[String: Any]] = []
    func add(_ event: [String: Any]) { lock.lock(); events.append(event); lock.unlock() }
    var all: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return events }
}

private final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RumToReplay] = []
    func add(_ message: RumToReplay) { lock.lock(); recorded.append(message); lock.unlock() }
    var messages: [RumToReplay] { lock.lock(); defer { lock.unlock() }; return recorded }
}
