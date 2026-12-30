//
//  SessionSnapshotStoreTests.swift
//  Coralogix
//

import XCTest
@testable import Coralogix

final class SessionSnapshotStoreTests: XCTestCase {

    private let crashedSessionRecord = SessionSnapshotRecord(sessionId: "crashed-session",
                                                             errorCount: 2,
                                                             viewCount: 3,
                                                             actionCount: 4,
                                                             hasRecording: true)

    private func record(_ sessionId: String, errorCount: Int = 0) -> SessionSnapshotRecord {
        SessionSnapshotRecord(sessionId: sessionId, errorCount: errorCount, viewCount: 1, actionCount: 0, hasRecording: false)
    }

    private func files(in directory: URL) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []))
    }

    private func setModified(_ date: Date, launchId: String, in directory: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date],
                                              ofItemAtPath: directory.appendingPathComponent("\(launchId).json").path)
    }

    /// GUARD. A launch's file as earlier versions wrote it — one encoded record — is still read
    /// after an upgrade, whatever the file holds from now on, and is not deleted as corrupt.
    func test_aFileOfAnEarlierVersion_holdingOneRecord_isStillRead() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let old = SessionSnapshotRecord(sessionId: "old", errorCount: 2, viewCount: 3, actionCount: 4, hasRecording: true,
                                        viewName: "Checkout", viewNumber: 1, appName: "TestApp", appVersion: "1.0",
                                        osVersion: "17.0")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: directory.appendingPathComponent("old-launch.json"))

        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "new")

        XCTAssertEqual(store.record(for: "old"), old)
        XCTAssertTrue(files(in: directory).contains("old-launch.json"), "not deleted as corrupt")
    }

    /// GUARD. Downgrade: an earlier version decodes a launch file as one record. A file this version
    /// writes, holding a previous record as well, still decodes that way, as its latest record.
    func test_aFileThisVersionWrites_decodesAsItsLatestRecord_inAnEarlierVersion() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "this-launch")
        let previous = record("previous-session", errorCount: 1)
        let latest = SessionSnapshotRecord(sessionId: "latest-session", errorCount: 2, viewCount: 3, actionCount: 4,
                                           hasRecording: true, viewName: "Checkout", viewNumber: 1, appName: "TestApp",
                                           appVersion: "1.0", osVersion: "17.0")
        store.persist(previous)
        store.persist(latest)
        XCTAssertEqual(SessionSnapshotStore.temporary(directory: directory, launchId: "later").record(for: previous.sessionId),
                       previous, "fixture: the file holds the previous record too")

        let bytes = try Data(contentsOf: directory.appendingPathComponent("this-launch.json"))
        XCTAssertEqual(try JSONDecoder().decode(SessionSnapshotRecord.self, from: bytes), latest)
    }

    /// RED-now. A session's recording flag only ever goes from false to true ("nothing clears it"):
    /// a final record of the session written after a late mark, still saying false, does not undo the
    /// mark, and a later launch reads the session as recorded.
    func test_aLateMark_survivesTheSessionsFinalRecordWrittenAfterIt() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "this-launch")
        store.persist(record("A"))
        store.markRecorded("A")
        store.persist(record("A", errorCount: 1)) // A's final record, built before the mark reached it
        store.persist(record("B"))

        XCTAssertEqual(store.record(for: "A")?.hasRecording, true, "this launch: the mark stays")
        let later = SessionSnapshotStore.temporary(directory: directory, launchId: "later")
        XCTAssertEqual(later.record(for: "A")?.hasRecording, true, "a later launch: the mark stays")
        XCTAssertEqual(later.record(for: "A")?.errorCount, 1, "fixture: the final record was written")
        XCTAssertEqual(later.record(for: "B")?.hasRecording, false, "B was never marked")
    }

    /// Replay can confirm an earlier launch's session after a relaunch; that launch's crash may be
    /// exported only on a later launch still, so its file keeps the mark too.
    func test_aMarkOnAnEarlierLaunchesSession_reachesALaterLaunch() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let crashed = SessionSnapshotStore.temporary(directory: directory, launchId: "crashed")
        crashed.persist(record("A"))
        crashed.persist(record("B"))

        let relaunch = SessionSnapshotStore.temporary(directory: directory, launchId: "relaunch")
        relaunch.markRecorded("A")
        relaunch.markRecorded("B")

        XCTAssertEqual(relaunch.earlierLaunchRecord(for: "A")?.hasRecording, true, "this launch")
        let later = SessionSnapshotStore.temporary(directory: directory, launchId: "later")
        XCTAssertEqual(later.earlierLaunchRecord(for: "A")?.hasRecording, true, "the earlier launch's previous session")
        XCTAssertEqual(later.earlierLaunchRecord(for: "B")?.hasRecording, true, "the earlier launch's latest session")
    }

    /// A launch whose file recovery already deleted stays deleted when one of its sessions is marked.
    func test_aMarkOnADiscardedLaunchesSession_doesNotWriteItsFileAgain() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "crashed").persist(record("A"))
        let relaunch = SessionSnapshotStore.temporary(directory: directory, launchId: "relaunch")
        relaunch.discardEarlierLaunch(of: "A")

        relaunch.markRecorded("A")

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("crashed.json").path))
    }

    /// A recovered crash is exported after init, and this launch's own first snapshot can be
    /// exported before it — that write must not take the crashed session's record away.
    func test_previousLaunchRecord_survivesThisLaunchsFirstSnapshot() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let store = SessionSnapshotStore.relaunched(after: crashedSessionRecord, directory: directory)
        let relaunchRecord = SessionSnapshotRecord(sessionId: "relaunch-session", errorCount: 0,
                                                   viewCount: 1, actionCount: 0, hasRecording: false)

        store.persist(relaunchRecord)

        XCTAssertEqual(store.record(for: "crashed-session"), crashedSessionRecord)
        XCTAssertEqual(store.record(for: "relaunch-session"), relaunchRecord)
        let nextLaunch = SessionSnapshotStore.temporary(directory: directory, launchId: "next-launch")
        XCTAssertEqual(nextLaunch.record(for: "relaunch-session"), relaunchRecord)
        XCTAssertEqual(nextLaunch.record(for: "crashed-session"), crashedSessionRecord,
                       "the relaunch wrote a file of its own, not over the crashed launch's")
    }

    /// A launch whose crash could not be read yet records its own session meanwhile: the launch
    /// that finally reads the crash still finds the crashed launch's record.
    func test_aLaunchsRecord_outlivesTheLaunchesAfterIt() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "crashed").persist(record("S1", errorCount: 2))
        SessionSnapshotStore.temporary(directory: directory, launchId: "locked").persist(record("S2"))
        SessionSnapshotStore.temporary(directory: directory, launchId: "locked-again").persist(record("S3"))

        let reading = SessionSnapshotStore.temporary(directory: directory, launchId: "reading")

        XCTAssertEqual(reading.record(for: "S1")?.errorCount, 2)
        XCTAssertNotNil(reading.record(for: "S3"))
    }

    func test_rotatedOutSessionsRecord_survivesTheNewSessionsFirstSnapshot() {
        let store = SessionSnapshotStore.temporary()
        let rotatedOutRecord = SessionSnapshotRecord(sessionId: "rotated-out-session", errorCount: 1,
                                                     viewCount: 2, actionCount: 3, hasRecording: false)
        store.persist(rotatedOutRecord)

        store.persist(record("new-session"))

        XCTAssertEqual(store.record(for: "rotated-out-session"), rotatedOutRecord)
    }

    func test_adjustErrorCount_neverGoesBelowZero() {
        let store = SessionSnapshotStore.relaunched(after: record("crashed-session"))

        XCTAssertEqual(store.adjustErrorCount(of: "crashed-session", by: -1)?.errorCount, 0)
    }

    func test_adjustErrorCount_ofAnEarlierLaunch_changesItInMemoryOnly() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let store = SessionSnapshotStore.relaunched(after: record("earlier", errorCount: 1), directory: directory)

        XCTAssertEqual(store.adjustErrorCount(of: "earlier", by: 1)?.errorCount, 2)
        XCTAssertEqual(store.adjustErrorCount(of: "earlier", by: 1)?.errorCount, 3, "counts on from the last error")
        XCTAssertEqual(SessionSnapshotStore.temporary(directory: directory, launchId: "next").record(for: "earlier")?.errorCount, 1,
                       "the file is the earlier launch's own")
    }

    // MARK: - Pruning

    /// A launch's file dates from its last write, which can be long before that launch crashed:
    /// age alone must not delete the record a late-read crash needs.
    func test_aRecordLastWrittenLongAgo_isKeptAtInit() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "idle-for-weeks").persist(record("old"))
        try setModified(Date().addingTimeInterval(-30 * 24 * 60 * 60), launchId: "idle-for-weeks", in: directory)

        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "current")

        XCTAssertNotNil(store.record(for: "old"))
        XCTAssertEqual(files(in: directory), ["idle-for-weeks.json"])
    }

    func test_onlyTheNewestLaunchesRecords_areKept() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let now = Date()
        let launches = SessionSnapshotStore.maxEarlierLaunches + 2
        for index in 0..<launches {
            SessionSnapshotStore.temporary(directory: directory, launchId: "launch-\(index)").persist(record("S\(index)"))
            try setModified(now.addingTimeInterval(TimeInterval(index - launches)), launchId: "launch-\(index)", in: directory)
        }

        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "current")

        XCTAssertNil(store.record(for: "S0"))
        XCTAssertNil(store.record(for: "S1"))
        XCTAssertNotNil(store.record(for: "S2"))
        XCTAssertNotNil(store.record(for: "S\(launches - 1)"))
        XCTAssertEqual(files(in: directory).count, SessionSnapshotStore.maxEarlierLaunches)
    }

    func test_aRecordThatCannotBeReadYet_isKept_andACorruptOneDeleted() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "locked").persist(record("S1"))
        let locked = directory.appendingPathComponent("locked.json")
        try Data("not a record".utf8).write(to: directory.appendingPathComponent("corrupt.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }

        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "current")

        XCTAssertNil(store.record(for: "S1"))
        XCTAssertEqual(files(in: directory), ["locked.json"])
    }

    func test_discardEarlierLaunch_deletesOnlyThatLaunchsFile_andKeepsItsRecordInMemory() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "crashed").persist(record("S1"))
        SessionSnapshotStore.temporary(directory: directory, launchId: "other").persist(record("S2"))
        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "current")
        store.persist(record("live"))

        store.discardEarlierLaunch(of: "S1")

        XCTAssertEqual(files(in: directory), ["other.json", "current.json"])
        XCTAssertNotNil(store.record(for: "S1"), "spans of the session can still be exported")
    }

    func test_discardEarlierLaunches_keepsOnlyTheNamedLaunchsFile() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "crashed").persist(record("S1"))
        SessionSnapshotStore.temporary(directory: directory, launchId: "other").persist(record("S2"))
        let store = SessionSnapshotStore.temporary(directory: directory, launchId: "current")
        store.persist(record("live"))

        SessionSnapshotStore.discardEarlierLaunches(in: directory, keeping: store.launchId)

        XCTAssertEqual(files(in: directory), ["current.json"])
        XCTAssertNotNil(store.record(for: "S2"))
        XCTAssertEqual(SessionSnapshotStore.temporary(directory: directory, launchId: "next").record(for: "live"),
                       record("live"))
    }

    /// The SDK initialized again in the same process writes over its launch's file.
    func test_aSecondStoreOfTheSameLaunch_writesOverItsFile() {
        let directory = SessionSnapshotStore.temporaryDirectory()
        SessionSnapshotStore.temporary(directory: directory, launchId: "process").persist(record("first-init"))
        let reinitialized = SessionSnapshotStore.temporary(directory: directory, launchId: "process")

        reinitialized.persist(record("second-init"))

        XCTAssertNotNil(reinitialized.record(for: "first-init"), "read at init, like any earlier record")
        XCTAssertEqual(files(in: directory), ["process.json"])
    }

    // MARK: - Upgrade from the keychain record

    func test_theKeychainRecordOfAnEarlierVersion_isMovedIntoAFile_andReadByLaterLaunches() throws {
        let directory = SessionSnapshotStore.temporaryDirectory()
        let keychain = MockKeyChain()
        keychain.writeStringToKeychain(service: Keys.service.rawValue, key: Keys.keySessionSnapshot.rawValue,
                                       value: try XCTUnwrap(crashedSessionRecord.json))

        let upgraded = SessionSnapshotStore.temporary(directory: directory, launchId: "upgraded", keychain: keychain)
        upgraded.persist(record("upgraded-session"))

        XCTAssertEqual(upgraded.record(for: "crashed-session"), crashedSessionRecord)
        XCTAssertNil(keychain.readStringFromKeychain(service: Keys.service.rawValue, key: Keys.keySessionSnapshot.rawValue))
        // The crash was not readable on the upgraded launch: the one after still has its record.
        let later = SessionSnapshotStore.temporary(directory: directory, launchId: "later", keychain: keychain)
        XCTAssertEqual(later.record(for: "crashed-session"), crashedSessionRecord)
    }

    func test_theKeychainRecord_staysWhenItsFileCannotBeWritten() throws {
        let blocker = SessionSnapshotStore.temporaryDirectory()
        // A file where the directory should be: nothing can be written under it.
        try Data().write(to: blocker)
        let keychain = MockKeyChain()
        keychain.writeStringToKeychain(service: Keys.service.rawValue, key: Keys.keySessionSnapshot.rawValue,
                                       value: try XCTUnwrap(crashedSessionRecord.json))

        let store = SessionSnapshotStore.temporary(directory: blocker, keychain: keychain)

        XCTAssertEqual(store.record(for: "crashed-session"), crashedSessionRecord)
        XCTAssertNotNil(keychain.readStringFromKeychain(service: Keys.service.rawValue, key: Keys.keySessionSnapshot.rawValue))
    }
}
