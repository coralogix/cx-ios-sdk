//
//  BackupManagerTests.swift
//
//  Storing and sending without the error-only rules: the caller says what is kept and when it is due.
//

import XCTest
@testable import Coralogix

final class BackupManagerTests: XCTestCase {

    private var directory: URL!
    private var clock: ManualDeliveryClock!
    private var uploads: RecordedUploads!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("BackupManager-\(UUID().uuidString)")
        clock = ManualDeliveryClock()
        uploads = RecordedUploads()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testWhatIsKept_isSentOnlyWhenAsked_thenItsFilesAreDeleted() {
        let backup = makeManager()
        keep(0..<3, sessionId: "s", in: backup)
        backup.waitUntilSettled()
        XCTAssertEqual(uploads.indices, [], "Nothing goes until the caller says so.")
        XCTAssertEqual(files(), ["s.jsonl", "s.meta.json"], "Precondition: it is on disk.")

        backup.send(["s"])
        advancePastGap(backup)

        XCTAssertEqual(uploads.indices, [[0, 1, 2]])
        XCTAssertEqual(files(), [])
    }

    func testOnlyTheSessionsAskedFor_areSent() {
        let backup = makeManager()
        keep(0..<1, sessionId: "a", in: backup)
        keep(1..<2, sessionId: "b", in: backup)

        backup.send(["b"])
        advancePastGap(backup)

        XCTAssertEqual(uploads.indices, [[1]])
        XCTAssertEqual(files(), ["a.jsonl", "a.meta.json"])
    }

    func testAfterAFailedWrite_theRestIsKeptInMemory_andSentAfterTheFile() {
        let writer = SwitchableWriter()
        let backup = makeManager(writer: writer)
        keep(0..<2, sessionId: "s", in: backup)
        writer.failsAppends = true
        keep(2..<4, sessionId: "s", in: backup)

        backup.send(["s"])
        advancePastGap(backup)
        advancePastGap(backup)

        XCTAssertEqual(uploads.indices, [[0, 1], [2, 3]])
    }

    func testShutDown_leavesTheRestToALaterInstance_untilThenItIsNotALeftover() {
        let first = makeManager()
        keep(0..<600, sessionId: "s", in: first)
        first.send(["s"])
        first.waitUntilSettled()
        let second = makeManager()
        XCTAssertEqual(adopt(in: second), [], "Its instance still has it.")

        first.shutDown()
        first.waitUntilSettled()
        XCTAssertEqual(adopt(in: second), ["s"])
        second.send(["s"])
        second.waitUntilSettled()

        XCTAssertEqual(uploads.indices, [Array(0..<500), Array(500..<600)], "It goes on where the first one stopped.")
    }

    func testAdoptLeftovers_handsTheCallerOnlyReadableOnesWithinTheAgeLimit() throws {
        let earlier = makeManager()
        keep(0..<1, sessionId: "s", in: earlier)
        earlier.shutDown()
        earlier.waitUntilSettled()
        try Data("not json".utf8).write(to: directory.appendingPathComponent("broken.meta.json"))
        let next = makeManager()

        XCTAssertEqual(adopt(in: next), ["s"])
        XCTAssertEqual(files(), ["s.jsonl", "s.meta.json"], "The unreadable one is deleted.")

        next.shutDown()
        next.waitUntilSettled()
        let pastTheLimit = Date().addingTimeInterval(CrashDeliveryScheduler.maxAge + 60)
        XCTAssertEqual(adopt(in: makeManager(), at: pastTheLimit), [])
        XCTAssertEqual(files(), [], "The expired one is deleted.")
    }

    // MARK: - Helpers

    private func makeManager(writer: BackupFileWriting = PosixFileWriter()) -> BackupManager {
        let uploads = self.uploads!
        return BackupManager(directory: directory, writer: writer, clock: clock, backgroundTasks: FakeBackgroundTasks(),
                             isOnline: { true }, upload: uploads.upload, cancelUpload: {})
    }

    private func keep(_ indices: Range<Int>, sessionId: String, in backup: BackupManager) {
        let store = backup.store
        store.lock.lock()
        defer { store.lock.unlock() }
        var session = store.sessionLocked(sessionId) ?? store.newSessionLocked(sessionId)
        indices.forEach { store.appendLocked(Data("{\"i\":\($0)}".utf8), to: &session) }
        store.updateLocked(session)
    }

    private func adopt(in backup: BackupManager, at now: Date = Date()) -> [String] {
        backup.store.adoptLeftovers(at: now) { $0 }.map(\.sessionId)
    }

    /// Lets the request after the one just answered go.
    private func advancePastGap(_ backup: BackupManager) {
        backup.waitUntilSettled()
        clock.advance(to: clock.now().addingTimeInterval(BackupSender.gapBetweenRequests))
        backup.waitUntilSettled()
    }

    private func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }
}

/// Delivers every request and records the events in it.
private final class RecordedUploads {
    private let lock = NSLock()
    private var requests: [[Int]] = []

    var indices: [[Int]] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func upload(_ events: [[String: Any]]) -> SpanUploadResult {
        lock.lock(); defer { lock.unlock() }
        requests.append(events.map { $0["i"] as? Int ?? -1 })
        return .delivered
    }
}

/// Fails appends on demand, the way a full disk does.
private final class SwitchableWriter: BackupFileWriting {
    var failsAppends = false
    private let real = PosixFileWriter()

    func append(_ data: Data, to url: URL) throws {
        if failsAppends { throw POSIXError(.ENOSPC) }
        try real.append(data, to: url)
    }

    func truncate(_ url: URL, to length: UInt64) { real.truncate(url, to: length) }

    func replace(_ url: URL, with data: Data) throws { try real.replace(url, with: data) }
}
