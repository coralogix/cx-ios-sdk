//
//  CrashRecoveryStoreTests.swift
//
//  Each crash report is kept as the SDK's own copy, with a delivery record written the first time
//  a launch reads it. A crash is sent as that record describes it on every launch until it is
//  delivered, so a crash recovered launches later still reports the session, view, counters and
//  versions it happened under. A crash whose session left no record is dropped.
//
//  A React Native fatal's own native report is a SIGABRT one: the exception records itself, then
//  aborts. A report with any other signal that still carries the fatal's C++ section or
//  `RCTFatalException` (another thread faulted first) is a signal crash, never dropped as the
//  fatal's report. No new symbol: the fix is in `CrashReportMapper.kind(of:context:)`'s rule.
//

import XCTest
import CrashReporter
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif

@testable import Coralogix

// MARK: - Fixtures

/// Records every request and answers each one with `result`.
private final class SwitchableUploader: SpanUploading {
    var result = SpanUploadResult.delivered
    private let lock = NSLock()
    private var _events: [[String: Any]] = []
    var events: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _events }

    static let serverError = SpanUploadResult(disposition: .retryable, httpStatus: 503, retryAfter: nil,
                                              countsAsFailedUpload: true)

    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult {
        lock.lock(); defer { lock.unlock() }
        _events.append(contentsOf: spans)
        return result
    }

    var crashes: [[String: Any]] {
        events.compactMap { event in
            let cxRum = (event[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any]
            let errorContext = cxRum?[Keys.errorContext.rawValue] as? [String: Any]
            return errorContext?[Keys.isCrash.rawValue] as? Bool == true ? cxRum : nil
        }
    }
}

/// Stands in for a wrapper's JS/Dart `beforeSend`: records what native hands over, and hands back
/// at once what `answer` makes of each event. With no `answer` it never hands anything back, like
/// a wrapper that is not listening.
private final class HybridBeforeSend {
    private let lock = NSLock()
    private var _handed: [[String: Any]] = []
    private let answer: (([String: Any]) -> [String: Any]?)?
    /// The SDK whose events these are; set once it exists.
    weak var sdk: CoralogixRum?

    init(answer: (([String: Any]) -> [String: Any]?)? = nil) {
        self.answer = answer
    }

    var answers: Bool { answer != nil }

    var handedCrashes: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return _handed.filter(Self.isCrash)
    }

    func receive(_ batch: [[String: Any]]) {
        lock.lock()
        _handed += batch
        lock.unlock()
        guard let answer else { return }
        let returned = batch.compactMap(answer)
        if !returned.isEmpty { sdk?.sendBeforeSendData(returned) }
    }

    static func isCrash(_ event: [String: Any]) -> Bool {
        let errorContext = CoralogixExporter.cxRum(of: event)?[Keys.errorContext.rawValue] as? [String: Any]
        return errorContext?[Keys.isCrash.rawValue] as? Bool == true
    }

    /// A `beforeSend` that keeps every event as it is.
    static let keepingEverything: ([String: Any]) -> [String: Any]? = { $0 }

    /// A `beforeSend` that drops every crash: the wrapper hands back the mark in its place.
    static let droppingCrashes: ([String: Any]) -> [String: Any]? = { event in
        isCrash(event) ? try? makeBeforeSendDroppedMark(for: event) : event
    }
}

private final class Counter {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}

/// `adopted: false` is the id minted at image load for a session the SDK never adopted: no
/// creation time, as a crash before init leaves it.
/// `app` is the crash context's section of that name, as JSON; nil for a report without one.
private func crashContext(sessionId: String?, adopted: Bool = true, app: String? = nil) -> Data? {
    let app = app.map { #","app":\#($0)"# } ?? ""
    return sessionId.map {
        adopted
            ? Data(#"{"v":1,"session":{"session_id":"\#($0)","session_creation_time":1700000000000,"is_session_sampled_in":true}\#(app)}"#.utf8)
            : Data(#"{"v":1,"session":{"session_id":"\#($0)"}}"#.utf8)
    }
}

/// A real report naming `sessionId` in its crash context, the way a crash in that session leaves one.
private func liveReportData(sessionId: String?, adopted: Bool = true, app: String? = nil,
                            exception: NSException? = nil) throws -> Data {
    let reporter = try XCTUnwrap(PLCrashReporter(configuration: PLCrashReporterConfig(signalHandlerType: .BSD,
                                                                                     symbolicationStrategy: [])))
    reporter.customData = crashContext(sessionId: sessionId, adopted: adopted, app: app)
    return try ANRThreads.withLiveReportLock {
        guard let exception else { return try reporter.generateLiveReportAndReturnError() }
        return try reporter.generateLiveReport(with: exception)
    }
}

/// The report React Native's fatal-error handler leaves. RN raises `RCTFatalException: <description>`
/// with the description as its reason; PLCrashReporter records the exception, then the process
/// aborts, so the report says SIGABRT. A live report says SIGTRAP instead, and is relabelled: both
/// names are seven bytes, so the protobuf stays valid.
private func reactNativeFatalReportData(sessionId: String, description: String, signal: String = "SIGABRT") throws -> Data {
    let exception = NSException(name: NSExceptionName("RCTFatalException: \(description)"), reason: description)
    return try relabelled(try liveReportData(sessionId: sessionId, exception: exception), signal: signal)
}

/// A live report's SIGTRAP renamed `signal`, a seven-byte name, so the protobuf stays valid.
private func relabelled(_ liveReport: Data, signal: String) throws -> Data {
    // Copied into bytes of its own: the report can come back over memory that cannot be written.
    var data = Data([UInt8](liveReport))
    // The signal message's `name` field: tag 1, length-delimited, 7 bytes.
    let liveSignal = Data([0x0A, 0x07]) + Data("SIGTRAP".utf8)
    let range = try XCTUnwrap(data.range(of: liveSignal), "a live report records SIGTRAP")
    XCTAssertNil(data.range(of: liveSignal, in: range.upperBound..<data.endIndex), "only the signal names it")
    let renamed = Data(signal.utf8)
    XCTAssertEqual(renamed.count, 7, "fixture: a seven-byte signal name")
    data.replaceSubrange(range, with: Data([0x0A, 0x07]) + renamed)
    return data
}

/// Leaves a crash in `store` as the load-time copy does, and returns it as recovery will read it.
@discardableResult
private func leaveCrash(in store: CrashDeliveryStore, sessionId: String?, adopted: Bool = true,
                        app: String? = nil) throws -> MappedCrash {
    try leaveCrash(in: store, data: try liveReportData(sessionId: sessionId, adopted: adopted, app: app))
}

@discardableResult
private func leaveCrash(in store: CrashDeliveryStore, data: Data) throws -> MappedCrash {
    let crash = CrashReportMapper.map(PLCrashReportReader(report: try PLCrashReport(data: data)))
    try FileManager.default.createDirectory(at: store.copiesDirectory, withIntermediateDirectories: true)
    try data.write(to: store.copiesDirectory.appendingPathComponent("\(crash.crashId).plcrash"))
    return crash
}

/// The process every report written by this test run names, and a relaunch that is not it.
private let thisProcess = ProcessIdentity.current
private let laterProcess = ProcessIdentity(pid: 1, startSecond: 1)

private func sessionRecord(of sessionId: String, view: String? = "Checkout", appVersion: String = "1.0",
                    errorCount: Int = 2) -> SessionSnapshotRecord {
    SessionSnapshotRecord(sessionId: sessionId, errorCount: errorCount, viewCount: 1, actionCount: 4,
                          hasRecording: false, viewName: view, viewNumber: view == nil ? nil : 0,
                          appName: "TestApp", appVersion: appVersion, osVersion: "17.0")
}

// MARK: - Recovery across launches

final class CrashRecoveryAcrossLaunchesTests: XCTestCase {

    private var launches: [CoralogixRum] = []

    override func tearDownWithError() throws {
        launches.forEach { $0.shutdown() }
        launches = []
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: .swift)
        try super.tearDownWithError()
    }

    /// A launch whose snapshot store holds `lastSession` from the launch before (or is `snapshots`),
    /// recovering from `store`, sending through `uploader`.
    @discardableResult
    private func launch(store: CrashDeliveryStore, lastSession: SessionSnapshotRecord? = nil,
                        snapshots: SessionSnapshotStore? = nil,
                        uploader: SwitchableUploader, version: String = "9.9",
                        ignoreErrors: [String] = [],
                        instrumentations: [CoralogixExporterOptions.InstrumentationType: Bool]? = nil,
                        beforeSend: (([String: Any]) -> [String: Any]?)? = nil,
                        framework: SdkFramework = .swift,
                        hybrid: HybridBeforeSend? = nil,
                        process: ProcessIdentity? = laterProcess) throws -> CoralogixRum {
        let manager = SessionManager(snapshotStore: snapshots ?? .relaunched(after: lastSession))
        manager.lastLaunchSession = nil
        var options = makeSamplingOptions(sampleRate: 100, exclude: [], instrumentations: instrumentations,
                                          ignoreErrors: ignoreErrors)
        options.version = version
        options.beforeSend = beforeSend
        launches.last?.shutdown() // the launch before has ended; a second init while it runs is ignored
        options.beforeSendCallBack = hybrid.map { wrapper in { wrapper.receive($0) } }
        let sdk = CoralogixRum(options: options, sdkFramework: framework, sessionManager: manager)
        hybrid?.sdk = sdk
        launches.append(sdk)
        sdk.crashDeliveryStore = store
        sdk.ownProcess = process
        try XCTUnwrap(sdk.coralogixExporter).spanUploader = uploader

        let clock = ManualDeliveryClock()
        let scheduler = CrashDeliveryScheduler(store: store, sender: sdk, clock: clock,
                                               backgroundTasks: FakeBackgroundTasks(), isOnline: { true })
        sdk.crashDeliveryScheduler = scheduler

        sdk.recoverPendingCrashes()
        let recovered = expectation(description: "recovery complete")
        sdk.completeCrashRecovery { recovered.fulfill() }
        if let hybrid, !hybrid.answers {
            // Nothing answers, so every send waits out its answer timeout. Each hand-over runs on
            // the batch worker, and has to be there before the clock runs that wait out.
            scheduler.waitUntilSettled()
            var sends = 0
            while let next = clock.nextDate {
                sends += 1
                let handedOver = sends
                wait(for: [expectation(for: NSPredicate { _, _ in hybrid.handedCrashes.count >= handedOver },
                                       evaluatedWith: nil)], timeout: 10)
                clock.advance(to: next)
                scheduler.waitUntilSettled()
            }
        } else {
            scheduler.waitUntilAnswered()
        }
        // Every retry slot passes at once: what this launch cannot deliver is left for the next.
        while let next = clock.nextDate {
            clock.advance(to: next)
            scheduler.waitUntilAnswered()
        }
        wait(for: [recovered], timeout: 10)
        return sdk
    }

    private func value(_ crash: [String: Any], _ context: Keys, _ key: Keys) -> Any? {
        (crash[context.rawValue] as? [String: Any])?[key.rawValue]
    }

    /// Launch 1 crashes in S1; launch 2 cannot deliver it; launch 3 runs with S1's snapshot long
    /// gone from the keychain and still reports S1, its view, counters and app version.
    func test_aCrashDeliveredTwoLaunchesLater_stillReportsItsOwnSession() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")

        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: failing)
        XCTAssertEqual(failing.crashes.count, 3, "launch 2 tried at 0 s, +30 s and +2 min")
        XCTAssertEqual(store.copies().count, 1, "an undelivered crash is kept")
        XCTAssertNotNil(store.record(for: crash.crashId))

        let delivering = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2", view: "Elsewhere", appVersion: "2.0"), uploader: delivering)

        let sent = try XCTUnwrap(delivering.crashes.first)
        XCTAssertEqual(value(sent, .sessionContext, .sessionId) as? String, "S1")
        XCTAssertEqual(value(sent, .viewContext, .view) as? String, "Checkout")
        XCTAssertEqual(value(sent, .versionMetaData, .appVersion) as? String, "1.0")
        XCTAssertTrue(store.copies().isEmpty, "a delivered crash's copy is deleted")
        XCTAssertNil(store.record(for: crash.crashId))
    }

    /// A crash in the app's own background handler comes before the session's record is written, so
    /// only the report knows the app had left. After `shutdown()` the report says the state is
    /// unknown. A report from an SDK that did not keep the state leaves it to the record.
    func test_aCrash_reportsTheStateItsReportHolds_andTheRecordsWithoutOne() throws {
        let cases: [(inReport: String?, inRecord: Bool, expected: Bool?)] = [
            (#"{"isForeground":false}"#, true, false),
            (#"{"isForeground":true}"#, false, true),
            ("{}", true, nil),
            (nil, false, false)
        ]
        for (inReport, inRecord, expected) in cases {
            let store = CrashDeliveryStore.temporary()
            try leaveCrash(in: store, sessionId: "S1", app: inReport)
            var record = sessionRecord(of: "S1")
            record.isForeground = inRecord

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: record, uploader: uploader)

            XCTAssertEqual(try XCTUnwrap(uploader.crashes.first)[Keys.isForeground.rawValue] as? Bool, expected,
                           "report \(String(describing: inReport)), record \(inRecord)")
        }
    }

    /// Launch 1 crashes in S1; launch 2 cannot read the crash yet (the device is still locked) and
    /// records a session of its own; launch 3 reads the crash and reports it with S1's counters,
    /// view and versions — not launch 2's, and not nothing.
    func test_aCrashReadOnlyAfterALaunchThatCouldNot_reportsItsOwnLaunchsRecord() throws {
        let store = CrashDeliveryStore.temporary()
        let snapshots = store.snapshotsDirectory
        SessionSnapshotStore.temporary(directory: snapshots, launchId: "crashed").persist(sessionRecord(of: "S1"))
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let copy = try XCTUnwrap(store.copies().first)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: copy.path)

        let locked = SwitchableUploader()
        let lockedLaunch = try launch(store: store, snapshots: .temporary(directory: snapshots, launchId: "locked"),
                                      uploader: locked, version: "2.0")
        try XCTUnwrap(lockedLaunch.coralogixExporter).sessionRecorder.waitForPendingWrites()
        XCTAssertTrue(locked.crashes.isEmpty, "the crash could not be read")
        XCTAssertNil(store.record(for: crash.crashId))
        let lockedFiles = try FileManager.default.contentsOfDirectory(atPath: snapshots.path)
        XCTAssertEqual(Set(lockedFiles), ["crashed.json", "locked.json"],
                       "the launch recorded its own session beside the crashed launch's record")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path)
        let delivering = SwitchableUploader()
        try launch(store: store, snapshots: .temporary(directory: snapshots, launchId: "unlocked"),
                   uploader: delivering, version: "3.0")

        let sent = try XCTUnwrap(delivering.crashes.first)
        XCTAssertEqual(value(sent, .sessionContext, .sessionId) as? String, "S1")
        XCTAssertEqual(value(sent, .viewContext, .view) as? String, "Checkout")
        XCTAssertEqual(value(sent, .versionMetaData, .appVersion) as? String, "1.0")
        XCTAssertEqual(value(sent, .snapshotContext, .errorCount) as? Int, 3, "the session's two errors and this crash")
        XCTAssertEqual(value(sent, .snapshotContext, .actionCount) as? Int, 4)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: snapshots.path)
        XCTAssertFalse(remaining.contains("crashed.json"), "read into the crash's record, then pruned")
        XCTAssertFalse(remaining.contains("locked.json"), "every crash was read: no earlier launch's record is needed")
    }

    /// A report the move could not take out of PLCrashReporter's slot is read on a later launch,
    /// which needs its launch's snapshot then; so are the other things that are still pending.
    func test_earlierLaunchesAreSpent_onlyWhenNothingCanStillNeedTheirSnapshots() {
        func spent(read: Bool = true, leftInReporter: Bool = false, hang: Bool = false,
                   recorded: Set<String>? = ["a"], lined: [String] = ["a"]) -> Bool {
            RecoveryOutcome(allCopiesRead: read, reportLeftInReporter: leftInReporter, hangMarkerLeft: hang,
                            recordedCrashIds: recorded, linedUpCrashIds: lined).earlierLaunchesAreSpent
        }
        XCTAssertTrue(spent())
        XCTAssertFalse(spent(leftInReporter: true), "a report is still in PLCrashReporter's slot")
        XCTAssertFalse(spent(read: false), "a copy could not be read")
        XCTAssertFalse(spent(hang: true), "a hang marker waits")
        XCTAssertFalse(spent(recorded: nil), "the records could not be read")
        XCTAssertFalse(spent(recorded: [], lined: ["a"]), "a crash has no record yet")
    }

    /// While a crash cannot be read, no earlier launch's record is pruned: it may be the crash's.
    func test_aLaunchWithACrashItCannotRead_prunesNoEarlierRecord() throws {
        let store = CrashDeliveryStore.temporary()
        let snapshots = store.snapshotsDirectory
        SessionSnapshotStore.temporary(directory: snapshots, launchId: "crashed").persist(sessionRecord(of: "S1"))
        SessionSnapshotStore.temporary(directory: snapshots, launchId: "ended-normally").persist(sessionRecord(of: "S0"))
        try leaveCrash(in: store, sessionId: "S1")
        let copy = try XCTUnwrap(store.copies().first)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: copy.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path) }

        try launch(store: store, snapshots: .temporary(directory: snapshots, launchId: "locked"), uploader: SwitchableUploader())

        let files = Set(try FileManager.default.contentsOfDirectory(atPath: snapshots.path))
        XCTAssertTrue(files.isSuperset(of: ["crashed.json", "ended-normally.json"]))
    }

    /// PLCrashReporter's single slot would have kept only the last of these. A report's time has
    /// one-second resolution, so these three usually tie: the order among equal times is not
    /// asserted here (`test_onlyTheNewestTenCopies_areKept` pins newest-first on distinct times).
    func test_threeUndeliveredCrashes_areAllSent_newestFirst() throws {
        let store = CrashDeliveryStore.temporary()
        var crashes: [MappedCrash] = []
        for session in ["S1", "S2", "S3"] {
            let crash = try leaveCrash(in: store, sessionId: session)
            store.save(.fixture(crashId: crash.crashId, sessionId: session, crashTime: crash.crashTime ?? Date(),
                                counters: sessionRecord(of: session)))
            crashes.append(crash)
        }

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: nil, uploader: uploader)

        let sessions = uploader.crashes.compactMap { value($0, .sessionContext, .sessionId) as? String }
        XCTAssertEqual(sessions.sorted(), ["S1", "S2", "S3"])
        let timeOf = Dictionary(uniqueKeysWithValues: zip(["S1", "S2", "S3"], crashes.map { $0.crashTime ?? .distantPast }))
        let sentTimes = sessions.compactMap { timeOf[$0] }
        XCTAssertEqual(sentTimes, sentTimes.sorted(by: >), "newest first")
        XCTAssertTrue(store.copies().isEmpty)
    }

    func test_aCrashSentOnEveryLaunch_reportsTheSameErrorCount_andChangesNoStore() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError

        for _ in 0..<3 {
            try launch(store: store, lastSession: sessionRecord(of: "S1", errorCount: 2), uploader: failing)
        }

        let counts = failing.crashes.map { value($0, .snapshotContext, .errorCount) as? Int }
        XCTAssertEqual(counts, Array(repeating: 3, count: 9),
                       "the session's two errors plus this crash, on each of 3 sends in each of 3 launches")
        XCTAssertEqual(store.record(for: crash.crashId)?.counters.errorCount, 2, "never written back")
    }

    /// The crash is rebuilt for every send, so a `beforeSend` that drops it on the retry is
    /// heard, and the crash is finished with.
    func test_everySend_runsBeforeSendAgain() throws {
        let store = CrashDeliveryStore.temporary()
        try leaveCrash(in: store, sessionId: "S1")
        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        let crashesSeen = Counter()

        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: failing, beforeSend: { event in
            let errorContext = event[Keys.errorContext.rawValue] as? [String: Any]
            guard errorContext?[Keys.isCrash.rawValue] as? Bool == true else { return event }
            return crashesSeen.increment() == 1 ? event : nil
        })

        XCTAssertEqual(crashesSeen.value, 2, "the first send and the +30 s retry")
        XCTAssertEqual(failing.crashes.count, 1)
        XCTAssertTrue(store.copies().isEmpty, "dropped by beforeSend on the retry: finished with")
    }

    /// A JS fatal in React Native reaches the next launch as the native report it left: one crash,
    /// shaped like every other aborted exception, with RN's repeated description cut from the name.
    func test_aReactNativeFatal_isSentAsOneCrash_signalShaped() throws {
        let store = CrashDeliveryStore.temporary()
        let description = "Unhandled JS Exception: TypeError: undefined is not a function"
        let data = try reactNativeFatalReportData(sessionId: "S1", description: description)
        let report = try PLCrashReport(data: data)
        let crash = try leaveCrash(in: store, data: data)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.count, 1)
        let sent = try XCTUnwrap(uploader.crashes.first)
        XCTAssertEqual(value(sent, .errorContext, .exceptionType) as? String, "SIGABRT")
        XCTAssertEqual(value(sent, .errorContext, .errorType) as? String, "SIGABRT")
        XCTAssertEqual(value(sent, .errorContext, .errorMessage) as? String, "RCTFatalException: \(description)")
        let threads = try XCTUnwrap(value(sent, .errorContext, .threads) as? [Any])
        XCTAssertEqual(threads.count, report.threads.count, "an exception crash sends every thread")
        XCTAssertGreaterThan(threads.count, 1)
        XCTAssertEqual(value(sent, .sessionContext, .sessionId) as? String, "S1")
        XCTAssertNil(store.record(for: crash.crashId))
        XCTAssertTrue(store.copies().isEmpty)
    }

    /// A crash before init names the id minted at image load, which the SDK never adopted.
    func test_aCrashInASessionNeverAdopted_isDropped_andItsCopyDeleted() throws {
        let store = CrashDeliveryStore.temporary()
        try leaveCrash(in: store, sessionId: "never-adopted", adopted: false)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "some-other-session"), uploader: uploader)

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertTrue(store.copies().isEmpty)
    }

    /// The record of an adopted session is written just after it starts: a crash in between
    /// is still that session's, with nothing counted yet.
    func test_aCrashInAnAdoptedSessionNotYetRecorded_isSent_withNothingCounted() throws {
        let store = CrashDeliveryStore.temporary()
        try leaveCrash(in: store, sessionId: "just-rotated")

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "some-other-session"), uploader: uploader)

        let crash = try XCTUnwrap(uploader.crashes.first)
        XCTAssertEqual(value(crash, .sessionContext, .sessionId) as? String, "just-rotated")
        XCTAssertEqual(value(crash, .snapshotContext, .errorCount) as? Int, 1, "only this crash")
    }

    /// With error reporting off, the copies made at image load are not sent, so not kept either.
    func test_withErrorsSwitchedOff_aCrashIsNeitherSentNorKept() throws {
        let store = CrashDeliveryStore.temporary()
        try leaveCrash(in: store, sessionId: "S1")

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader, instrumentations: [.errors: false])

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertTrue(store.copies().isEmpty)
    }

    func test_aCorruptCopy_isDeleted_andAnUnreadableOneKept() throws {
        let store = CrashDeliveryStore.temporary()
        try FileManager.default.createDirectory(at: store.copiesDirectory, withIntermediateDirectories: true)
        let corrupt = store.copiesDirectory.appendingPathComponent("corrupt.plcrash")
        try Data("not a report".utf8).write(to: corrupt)
        let locked = store.copiesDirectory.appendingPathComponent("locked.plcrash")
        try liveReportData(sessionId: "S1").write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }

        XCTAssertEqual(CoralogixRum.readCopy(locked).isNotReadableYet, true)
        try launch(store: store, lastSession: nil, uploader: SwitchableUploader())

        XCTAssertFalse(FileManager.default.fileExists(atPath: corrupt.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: locked.path), "a file that cannot be read yet is not corrupt")
    }

    /// The backend refuses `arch` in an error unless the app is React Native or Flutter.
    func test_aNativeCrash_carriesArch_onlyInAHybridApp() throws {
        for (framework, expected) in [(SdkFramework.swift, nil), (.reactNative(version: "0.16.0"), "arm64")] {
            let store = CrashDeliveryStore.temporary()
            try leaveCrash(in: store, sessionId: "S1")
            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader, framework: framework)

            let crash = try XCTUnwrap(uploader.crashes.first, "\(framework)")
            let errorContext = try XCTUnwrap(crash[Keys.errorContext.rawValue] as? [String: Any])
            XCTAssertNotNil(errorContext[Keys.baseAddress.rawValue], "\(framework)")
            XCTAssertEqual(errorContext[Keys.arch.rawValue] as? String, expected, "\(framework)")
        }
    }

    func test_aHybridCrash_isSentOnce_andNothingIsKeptOnDisk() throws {
        let store = CrashDeliveryStore.temporary()
        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        let sdk = try launch(store: store, lastSession: nil, uploader: failing)

        sdk.reportError(message: "TypeError: undefined is not a function", stackTrace: [], errorType: "TypeError",
                        isCrash: true)
        // The crash's span ends asynchronously and the SDK flushes it itself, so a flush from here
        // can run before it: wait for the upload instead.
        let sent = expectation(for: NSPredicate { _, _ in !failing.crashes.isEmpty }, evaluatedWith: nil)
        wait(for: [sent], timeout: 10)
        XCTAssertEqual(failing.crashes.count, 1)

        let relaunch = SwitchableUploader()
        try launch(store: store, lastSession: nil, uploader: relaunch)
        XCTAssertTrue(relaunch.crashes.isEmpty, "a hybrid crash whose upload failed is not sent again")
        XCTAssertTrue(store.copies().isEmpty)
    }

    func test_theEarlierHybridCrashFile_isDeleted_withoutSendingIt() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("CoralogixRum", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy = folder.appendingPathComponent("pending_crash_events.json")
        try Data(#"[{"error_message":"old hybrid crash","store_event_id":"x"}]"#.utf8).write(to: legacy)

        let uploader = SwitchableUploader()
        try launch(store: CrashDeliveryStore(directory: base), lastSession: nil, uploader: uploader)

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(uploader.crashes.isEmpty)
    }
}

private extension CoralogixRum.CopyReadResult {
    var isNotReadableYet: Bool {
        if case .notReadableYet = self { return true }
        return false
    }
}

// MARK: - The store and the copy

final class CrashDeliveryStoreTests: XCTestCase {

    func test_onlyTheNewestTenCopies_areKept() throws {
        let store = CrashDeliveryStore.temporary()
        try FileManager.default.createDirectory(at: store.copiesDirectory, withIntermediateDirectories: true)
        let crashes = (0..<11).map { index -> (URL, MappedCrash) in
            let url = store.copiesDirectory.appendingPathComponent("\(index).plcrash")
            return (url, makeCrash(id: "c\(index)", time: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index))))
        }

        let (kept, dropped) = CoralogixRum.newest(crashes.shuffled(), limit: CrashDeliveryStore.maxPerKind)

        XCTAssertEqual(kept.map(\.crash.crashId), (1...10).reversed().map { "c\($0)" })
        XCTAssertEqual(dropped.map(\.crash.crashId), ["c0"])
    }

    func test_aRecordsFileThatCannotBeRead_isNotOverwritten() throws {
        let store = CrashDeliveryStore.temporary()
        store.save(.fixture(crashId: "first"))
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: store.copiesDirectory.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent == "crash_delivery.json" })
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertNil(try? Data(contentsOf: file), "precondition: the file cannot be read")

        store.save(.fixture(crashId: "second"))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertNotNil(store.record(for: "first"), "an unreadable file is not corrupt; it must survive")
        XCTAssertNil(store.record(for: "second"), "nothing is written while the file cannot be read")
    }

    /// Every `CoralogixRum` has its own store over the same records file, so two of them saving at
    /// once must not lose each other's records.
    func test_twoStoresOnTheSameFile_keepEveryRecordEitherSaves() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashDeliveryStore-\(UUID().uuidString)", isDirectory: true)
        let stores = [CrashDeliveryStore(directory: directory), CrashDeliveryStore(directory: directory)]

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            stores[index % 2].save(.fixture(crashId: "crash-\(index)"))
        }

        let missing = (0..<200).filter { stores[0].record(for: "crash-\($0)") == nil }
        XCTAssertEqual(missing, [], "records saved through one store were overwritten by the other")
    }

    func test_aCorruptRecordsFile_isReplaced() throws {
        let store = CrashDeliveryStore.temporary()
        store.save(.fixture(crashId: "first"))
        let file = store.copiesDirectory.deletingLastPathComponent().appendingPathComponent("crash_delivery.json")
        try Data("garbage".utf8).write(to: file)

        store.save(.fixture(crashId: "second"))

        XCTAssertNotNil(store.record(for: "second"))
    }

    // MARK: Moving PLCrashReporter's pending report

    private func reporterWithPendingReport() throws -> PLCrashReporter {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("plcr-\(UUID().uuidString)").path
        let reporter = try XCTUnwrap(PLCrashReporter(configuration: PLCrashReporterConfig(
            signalHandlerType: .BSD, symbolicationStrategy: [], basePath: base)))
        let path = try XCTUnwrap(reporter.crashReportPath())
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try liveReportData(sessionId: "S1").write(to: URL(fileURLWithPath: path))
        XCTAssertTrue(reporter.hasPendingCrashReport())
        return reporter
    }

    func test_thePendingReport_isMovedIntoACopyNamedByItsUUID() throws {
        let reporter = try reporterWithPendingReport()
        let store = CrashDeliveryStore.temporary()

        XCTAssertTrue(CRXCrashBootstrap.movePendingReport(of: reporter, toDirectory: store.copiesDirectory))

        XCTAssertFalse(reporter.hasPendingCrashReport(), "the slot is emptied once the copy is written")
        let copy = try XCTUnwrap(store.copies().first)
        XCTAssertNotNil(UUID(uuidString: copy.deletingPathExtension().lastPathComponent))
    }

    func test_aCopyThatCannotBeWritten_leavesThePendingReport() throws {
        let reporter = try reporterWithPendingReport()
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)

        XCTAssertFalse(CRXCrashBootstrap.movePendingReport(of: reporter,
                                                           toDirectory: blocker.appendingPathComponent("crashes")))

        XCTAssertTrue(reporter.hasPendingCrashReport(), "a later attempt can still copy it")
    }

    private func makeCrash(id: String, time: Date) -> MappedCrash {
        MappedCrash(crashId: id, crashTime: time, kind: .signal, exceptionType: "SIGSEGV",
                    errorMessage: "SIGSEGV", processName: nil, applicationIdentifier: nil, pid: 1, threadsJSON: "[]",
                    triggeredByThread: nil, baseAddress: nil, arch: nil, context: nil)
    }
}

// MARK: - Fatal hangs

private let thisProcessStart = ColdDetector.processStartTime().map(Date.init(timeIntervalSinceReferenceDate:))

/// The threads a hang marker carries: main first, as the watchdog captured them.
private let hangThreads = CrashReportMapper.watchdogThreadsJSON([
    CrashThread(number: 0, crashed: false, frames: [CrashStackFrame(frameNumber: "0", binary: "HostApp",
                                                                     functionAddressCalled: "0x100000010",
                                                                     base: "0x100000000", offset: "16")]),
    CrashThread(number: 1, crashed: true, frames: [])
])

private func hangMarker(session: String?, sampledIn: Bool = true, pid: Int32 = 4242,
                        processStartTime: Date? = nil,
                        detectedAt: Date = Date(timeIntervalSinceNow: -60),
                        liveDelivered: Bool = false) -> HangMarker {
    HangMarker(detectedAt: detectedAt, pid: pid, processStartTime: processStartTime,
               session: session.map { .init(id: $0, creationDate: 1_700_000_000, sampledIn: sampledIn) },
               threads: hangThreads, liveDelivered: liveDelivered)
}

extension CrashRecoveryAcrossLaunchesTests {

    private func errorType(_ crash: [String: Any]) -> String? {
        value(crash, .errorContext, .errorType) as? String
    }

    /// The process ended during the hang, before its own event left: the next launch reports it,
    /// once, in the session, on the screen and at the time it was detected.
    func test_aHangTheLaunchEndedDuring_isSentOnceByTheNextLaunch_asItHappened() throws {
        let store = CrashDeliveryStore.temporary()
        let marker = hangMarker(session: "S1")
        store.writeHangMarker(marker)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.count, 1)
        let anr = try XCTUnwrap(uploader.crashes.first)
        XCTAssertEqual(errorType(anr), "ANR")
        XCTAssertEqual(value(anr, .errorContext, .errorMessage) as? String, "Application Not Responding")
        XCTAssertEqual(value(anr, .errorContext, .isCrash) as? Bool, true)
        XCTAssertEqual(value(anr, .eventContext, .source) as? String, EventSource.anr.rawValue,
                       "a fatal hang is sourced by how it was caught; is_crash carries the fatality")
        XCTAssertEqual((value(anr, .errorContext, .threads) as? [Any])?.count, 2)
        XCTAssertEqual(value(anr, .sessionContext, .sessionId) as? String, "S1")
        XCTAssertEqual(value(anr, .viewContext, .view) as? String, "Checkout")
        XCTAssertEqual(value(anr, .snapshotContext, .errorCount) as? Int, 3, "the session's two errors and this hang")
        let timestamp = try XCTUnwrap((anr[Keys.timestamp.rawValue] as? NSNumber)?.doubleValue)
        XCTAssertEqual(timestamp, marker.detectedAt.timeIntervalSince1970 * 1000, accuracy: 1)
        XCTAssertNil(store.hangMarker())
        XCTAssertTrue(store.hangs().isEmpty, "a delivered hang's file is deleted")

        let again = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: again)
        XCTAssertTrue(again.crashes.isEmpty)
    }

    /// Stored hangs share the crashes' schedule: one that cannot be delivered is kept and sent later.
    func test_anUndeliveredHang_isKept_andSentByALaterLaunch() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(hangMarker(session: "S1"))

        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: failing)
        XCTAssertEqual(failing.crashes.count, 3, "0 s, +30 s and +2 min")
        XCTAssertEqual(store.hangs().count, 1)

        let delivering = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: delivering)
        XCTAssertEqual(delivering.crashes.map(errorType), ["ANR"])
        XCTAssertEqual(value(try XCTUnwrap(delivering.crashes.first), .sessionContext, .sessionId) as? String, "S1")
    }

    func test_aHangWhoseLaunchThenCrashed_isReportedAsTheCrashAlone() throws {
        let store = CrashDeliveryStore.temporary()
        // The hang is detected first, then the same process crashes; a live report can take a
        // few seconds to write on a slow machine, so the crash time is taken after the marker.
        store.writeHangMarker(hangMarker(session: "S1", pid: getpid(), processStartTime: thisProcessStart,
                                         detectedAt: Date()))
        try leaveCrash(in: store, sessionId: "S1")

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.count, 1)
        XCTAssertNotEqual(errorType(try XCTUnwrap(uploader.crashes.first)), "ANR")
        XCTAssertNil(store.hangMarker())
    }

    /// A pid can be reused: a later launch that happens to get the hung one's pid and crashes is
    /// told apart by when its process started.
    func test_aCrashOfAnotherLaunchWithTheSamePid_doesNotSuppressTheHang() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(hangMarker(session: "S1", pid: getpid(),
                                         processStartTime: Date(timeIntervalSinceNow: -3600), detectedAt: Date()))
        try leaveCrash(in: store, sessionId: "S1")

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(Set(uploader.crashes.map(errorType)), ["SIGTRAP", "ANR"])
    }

    /// A records file that cannot be read yet leaves the hang for a later launch, rather than
    /// storing a hang without its record or deleting one as orphaned.
    func test_anUnreadableRecordsFile_keepsTheHangForALaterLaunch() throws {
        let store = CrashDeliveryStore.temporary()
        let records = store.hangsDirectory.deletingLastPathComponent().appendingPathComponent("crash_delivery.json")
        try FileManager.default.createDirectory(at: records.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: records)
        store.writeHangMarker(hangMarker(session: "S1"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: records.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: records.path) }

        let locked = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: locked)
        XCTAssertTrue(locked.crashes.isEmpty)
        XCTAssertNotNil(store.hangMarker(), "the marker stays to be recorded later")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: records.path)
        let unlocked = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: unlocked)
        XCTAssertEqual(unlocked.crashes.map(errorType), ["ANR"])
    }

    /// Native crashes go first, then hangs, as Android sends them.
    func test_aCrashAndAHangOfDifferentLaunches_areBothSent_theCrashFirst() throws {
        let store = CrashDeliveryStore.temporary()
        try leaveCrash(in: store, sessionId: "S1")
        store.writeHangMarker(hangMarker(session: "S1", pid: 1, detectedAt: Date(timeIntervalSinceNow: 30)))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.map(errorType), ["SIGTRAP", "ANR"],
                       "the hang is the newer, and still goes after the crash")
    }

    func test_aHangItsOwnEventReported_isNotReportedAgain() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(hangMarker(session: "S1", liveDelivered: true))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertNil(store.hangMarker())
        XCTAssertTrue(store.hangs().isEmpty)
    }

    func test_aHangInASampledOutSession_isNeitherSentNorKept() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(hangMarker(session: "S1", sampledIn: false))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertTrue(store.hangs().isEmpty)
    }

    func test_ignoreErrorsNamingANR_dropsTheHang() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(hangMarker(session: "S1"))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader, ignoreErrors: ["ANR"])

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertTrue(store.hangs().isEmpty)
    }

    func test_aHangInASessionNeverAdopted_isDropped() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(HangMarker(detectedAt: Date(timeIntervalSinceNow: -60), pid: 4242,
                                         session: .init(id: "never-adopted", creationDate: nil, sampledIn: nil),
                                         threads: nil, liveDelivered: false))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: uploader)

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertNil(store.hangMarker())
        XCTAssertTrue(store.hangs().isEmpty)
    }

    func test_withANRsSwitchedOff_aHangIsNotSent() throws {
        let store = CrashDeliveryStore.temporary()
        store.writeHangMarker(hangMarker(session: "S1"))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader, instrumentations: [.anr: false])

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertNil(store.hangMarker())
    }
}

// MARK: - React Native fatals

/// The plugin reports a JS error's message and its name apart, as `error.message` and `error.name`.
private let jsMessage = "undefined is not a function"
/// The reason of the `RCTFatalException` React Native ends the process with for `jsMessage`.
private let jsFatalDescription = reactNativeReason(name: "TypeError", message: jsMessage)

/// What `RCTFatal` gives as the exception's reason for a JS fatal: `RCTExceptionsManager`'s
/// description, cut to 175 UTF-16 units with "..." by `RCTFormatError`, then the JS stack.
private func reactNativeReason(name: String, message: String) -> String {
    let description = "Unhandled JS Exception: \(name): \(message), js engine: hermes"
    let units = Array(description.utf16)
    let kept = units.count > 175 ? (String(utf16CodeUnits: Array(units.prefix(175)), count: 175) + "...") : description
    return kept + ", stack:\nonPress@12:4\n"
}

/// What a bridgeless app's `jsi::JSError` gives as `what()`: React Native 0.75's prefix, the
/// reason, the JS stack — kept, as the terminate handler keeps it, to 256 bytes, never mid-character.
private func bridgelessWhat(reason: String) -> String {
    let full = "Exception in HostFunction: \(reason)\n\nError: Exception in HostFunction: \(reason)\n    at reportFatal"
    var kept = String.UnicodeScalarView()
    var bytes = 0
    for scalar in full.unicodeScalars {
        bytes += String(scalar).utf8.count
        if bytes > 256 { break }
        kept.append(scalar)
    }
    return String(kept)
}

/// The fatal React Native's error handler reports, kept by this test process in session `session`;
/// by default its live send was never delivered.
private func heldFatal(session: String = "S1", process: ProcessIdentity? = thisProcess,
                       crashTime: Date = Date(timeIntervalSinceNow: -60),
                       liveDelivered: Bool? = nil, message: String = jsMessage,
                       errorType: String = "TypeError") throws -> HeldJsFatal {
    HeldJsFatal(crashId: HeldJsFatal.crashIdPrefix + UUID().uuidString,
                process: try XCTUnwrap(process, "the kernel names this process"),
                crashTime: crashTime,
                session: .init(id: session, creationDate: 1_700_000_000, sampledIn: true),
                fields: ErrorFields(domain: "", message: message, isCrash: true, errorType: errorType,
                                    stackTraceJson: #"[{"fileName":"index.bundle","lineNumber":12}]"#),
                liveDelivered: liveDelivered)
}

/// The report a bridgeless app leaves: RN converts `RCTFatalException` to a C++ `jsi::JSError`,
/// which the terminate handler records, and then aborts: the report says SIGABRT. `signal` names
/// another thread's fault that won the crash guard and still carries this section.
private func bridgelessFatalReportData(sessionId: String, cxxType: String = CoralogixRum.jsErrorCxxType,
                                       what: String = bridgelessWhat(reason: jsFatalDescription),
                                       signal: String = "SIGABRT") throws -> Data {
    let whatJson = String(decoding: try JSONSerialization.data(withJSONObject: [what], options: [.fragmentsAllowed]),
                          as: UTF8.self).dropFirst().dropLast()
    let reporter = try XCTUnwrap(PLCrashReporter(configuration: PLCrashReporterConfig(signalHandlerType: .BSD,
                                                                                     symbolicationStrategy: [])))
    reporter.customData = Data(#"{"v":1,"session":{"session_id":"\#(sessionId)","session_creation_time":1700000000000,"is_session_sampled_in":true},"cxx":{"type":"\#(cxxType)","what":\#(whatJson)}}"#.utf8)
    return try relabelled(try ANRThreads.withLiveReportLock { try reporter.generateLiveReportAndReturnError() }, signal: signal)
}

extension CrashRecoveryAcrossLaunchesTests {

    private func store(_ fatal: HeldJsFatal, in store: CrashDeliveryStore) {
        XCTAssertTrue(store.storeJsFatal(fatal))
    }

    private func keptFatal(in store: CrashDeliveryStore) throws -> HeldJsFatal {
        let file = try XCTUnwrap(store.jsFatals().first)
        guard case .readable(let fatal) = CoralogixRum.readJsFatal(file) else { throw XCTSkip("not readable") }
        return fatal
    }

    /// Sent now, as on Android, and kept with its process for the next launch, marked delivered.
    func test_reactNativesFatal_isSentLive_andKeptForTheNextLaunch() throws {
        let store = CrashDeliveryStore.temporary()
        let uploader = SwitchableUploader()
        let sdk = try launch(store: store, uploader: uploader, framework: .reactNative(version: "0.19.1"),
                             process: thisProcess)
        sdk.coralogixExporter?.getAppStateManager().enterForeground()

        sdk.reportError(message: jsMessage, stackTrace: [], errorType: "TypeError", isCrash: true, source: "crash")
        let delivered = expectation(for: NSPredicate { _, _ in (try? self.keptFatal(in: store))?.liveDelivered == true },
                                    evaluatedWith: nil)
        sdk.flush()
        wait(for: [delivered], timeout: 10)

        XCTAssertEqual(uploader.crashes.count, 1)
        let sent = try XCTUnwrap(uploader.crashes.first)
        XCTAssertEqual(value(sent, .errorContext, .errorMessage) as? String, jsMessage)
        XCTAssertEqual(value(sent, .errorContext, .errorType) as? String, "TypeError")
        XCTAssertEqual(value(sent, .eventContext, .source) as? String, EventSource.crash.rawValue)
        let fatal = try keptFatal(in: store)
        XCTAssertEqual(fatal.isForeground, true)
        XCTAssertEqual(fatal.process, thisProcess)
        XCTAssertEqual(fatal.fields.message, jsMessage)
        XCTAssertEqual(fatal.session.id, sdk.liveCrashSession?.id)
    }

    /// The process can outlive the fatal and leave the screen; one kept by an earlier SDK has no
    /// state of its own.
    func test_aFatalSentByTheNextLaunch_reportsTheStateItHappenedIn_andTheRecordsWithoutOne() throws {
        for (kept, expected) in [(true, true), (nil, false)] as [(Bool?, Bool)] {
            let store = CrashDeliveryStore.temporary()
            var fatal = try heldFatal()
            fatal.isForeground = kept
            self.store(fatal, in: store)
            var record = sessionRecord(of: "S1")
            record.isForeground = false

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: record, uploader: uploader)

            XCTAssertEqual(try XCTUnwrap(uploader.crashes.first)[Keys.isForeground.rawValue] as? Bool, expected)
        }
    }

    /// The usual case: delivered live, so the next launch only drops the native report it left.
    func test_aFatalDeliveredLive_dropsItsNativeReport_andIsNotSentAgain() throws {
        for data in [try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription),
                     try bridgelessFatalReportData(sessionId: "S1")] {
            let store = CrashDeliveryStore.temporary()
            self.store(try heldFatal(liveDelivered: true), in: store)
            try leaveCrash(in: store, data: data)

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

            XCTAssertTrue(uploader.crashes.isEmpty)
            XCTAssertTrue(store.copies().isEmpty)
            XCTAssertTrue(store.jsFatals().isEmpty)
            XCTAssertEqual(store.recordedCrashIds(), [])
        }
    }

    /// Its native report cannot be read yet: the fatal is kept, so the report is still dropped once
    /// a later launch reads it.
    func test_aFatalWhoseNativeReportCannotBeReadYet_isKeptUntilItCanBeDropped() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(liveDelivered: true), in: store)
        let locked = store.copiesDirectory.appendingPathComponent("locked.plcrash")
        try FileManager.default.createDirectory(at: store.copiesDirectory, withIntermediateDirectories: true)
        try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)

        let first = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: first)
        XCTAssertTrue(first.crashes.isEmpty)
        XCTAssertEqual(store.jsFatals().count, 1, "kept while its report cannot be read")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
        let second = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: second)
        XCTAssertTrue(second.crashes.isEmpty, "the report is dropped, the fatal was delivered live")
        XCTAssertTrue(store.copies().isEmpty)
        XCTAssertTrue(store.jsFatals().isEmpty)
    }

    /// Delivered live with no native report (React Native did not end the process): nothing more.
    func test_aFatalDeliveredLiveWithNoNativeReport_isNotSentAgain() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(liveDelivered: true), in: store)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertTrue(store.jsFatals().isEmpty)
    }

    /// Only React Native's own fatal handler ends in a native report of the same error.
    func test_everyOtherHybridError_isSentLive_andNothingIsHeld() throws {
        let cases: [(SdkFramework, Bool, String?)] = [(.reactNative(version: "0.19.1"), true, "captured"),
                                                      (.reactNative(version: "0.19.1"), false, "crash"),
                                                      (.flutter(version: "0.22.2"), true, "crash"),
                                                      (.swift, true, "crash")]
        for (framework, isCrash, source) in cases {
            let store = CrashDeliveryStore.temporary()
            let uploader = SwitchableUploader()
            let sdk = try launch(store: store, uploader: uploader, framework: framework, process: thisProcess)

            sdk.reportError(message: jsMessage, stackTrace: [], errorType: "TypeError", isCrash: isCrash, source: source)
            let sent = expectation(for: NSPredicate { _, _ in
                uploader.events.contains { event in
                    let cxRum = (event[Keys.text.rawValue] as? [String: Any])?[Keys.cxRum.rawValue] as? [String: Any]
                    return (cxRum?[Keys.errorContext.rawValue] as? [String: Any])?[Keys.errorMessage.rawValue] as? String == jsMessage
                }
            }, evaluatedWith: nil)
            sdk.flush()
            wait(for: [sent], timeout: 10)
            XCTAssertTrue(store.jsFatals().isEmpty, "\(framework) \(isCrash) \(String(describing: source))")
        }
    }

    /// A live send that was never delivered: the next launch sends the JS error again, as it would
    /// have been sent live, in place of the `RCTFatalException` report its process left.
    func test_aHeldFatal_isSentOnce_inPlaceOfItsProcesssNativeReport() throws {
        let store = CrashDeliveryStore.temporary()
        let fatal = try heldFatal()
        self.store(fatal, in: store)
        try leaveCrash(in: store, data: try reactNativeFatalReportData(sessionId: "S1",
                                                                         description: jsFatalDescription))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader,
                   framework: .reactNative(version: "0.19.1"))

        XCTAssertEqual(uploader.crashes.count, 1)
        let sent = try XCTUnwrap(uploader.crashes.first)
        XCTAssertEqual(value(sent, .errorContext, .errorMessage) as? String, jsMessage)
        XCTAssertEqual(value(sent, .errorContext, .errorType) as? String, "TypeError")
        XCTAssertNotNil(value(sent, .errorContext, .originalStackTrace))
        XCTAssertNil(value(sent, .errorContext, .exceptionType), "not the native report")
        XCTAssertNil(value(sent, .errorContext, .threads))
        XCTAssertEqual(value(sent, .eventContext, .source) as? String, EventSource.crash.rawValue)
        XCTAssertEqual(value(sent, .sessionContext, .sessionId) as? String, "S1")
        XCTAssertEqual(value(sent, .viewContext, .view) as? String, "Checkout")
        XCTAssertEqual(value(sent, .snapshotContext, .errorCount) as? Int, 3, "the session's two errors and this one")
        let timestamp = try XCTUnwrap((sent[Keys.timestamp.rawValue] as? NSNumber)?.doubleValue)
        XCTAssertEqual(timestamp, fatal.crashTime.timeIntervalSince1970 * 1000, accuracy: 1)
        XCTAssertTrue(store.copies().isEmpty)
        XCTAssertTrue(store.jsFatals().isEmpty)
        XCTAssertEqual(store.recordedCrashIds(), [])

        let again = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: again)
        XCTAssertTrue(again.crashes.isEmpty)
    }

    func test_aBridgelessAppsJSErrorReport_isReplacedToo() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)
        let native = try leaveCrash(in: store, data: try bridgelessFatalReportData(sessionId: "S1"))
        XCTAssertEqual(native.kind, .cxx)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.map { value($0, .errorContext, .errorMessage) as? String }, [jsMessage])
        XCTAssertTrue(store.copies().isEmpty)
    }

    /// Two events rather than none: a report the fatal cannot be proven to have left is sent.
    func test_aReportItsProcessDidNotLeaveAsAJsFatal_isSentAlongside() throws {
        let otherStart = try XCTUnwrap(thisProcess).startSecond - 1
        let reports: [(String, Data, HeldJsFatal)] = [
            ("another process", try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription),
             try heldFatal(process: ProcessIdentity(pid: getpid(), startSecond: otherStart))),
            ("a signal", try liveReportData(sessionId: "S1"), try heldFatal()),
            ("another C++ exception", try bridgelessFatalReportData(sessionId: "S1", cxxType: "St13runtime_error"),
             try heldFatal()),
        ]
        for (name, data, fatal) in reports {
            let store = CrashDeliveryStore.temporary()
            self.store(fatal, in: store)
            try leaveCrash(in: store, data: data)

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

            XCTAssertEqual(uploader.crashes.count, 2, name)
            XCTAssertTrue(store.copies().isEmpty, name)
            XCTAssertTrue(store.jsFatals().isEmpty, name)
        }
    }

    /// RED-now. Another thread's fault won the crash guard while the JS fatal was ending the process:
    /// the report says SIGSEGV but still carries the fatal's C++ section or `RCTFatalException`. It is
    /// not the fatal's own report — only a SIGABRT one is — so both are sent: the JS error again (its
    /// live send was never delivered) and the native crash as a signal crash. Two events, never none.
    func test_aSegfaultCarryingTheFatalsSections_isSentAlongsideTheHeldFatal() throws {
        let reports: [(String, Data)] = [
            ("bridge", try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription, signal: "SIGSEGV")),
            ("bridgeless", try bridgelessFatalReportData(sessionId: "S1", signal: "SIGSEGV")),
        ]
        for (name, data) in reports {
            let store = CrashDeliveryStore.temporary()
            self.store(try heldFatal(), in: store)
            try leaveCrash(in: store, data: data)

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

            let messages = uploader.crashes.compactMap { value($0, .errorContext, .errorMessage) as? String }
            XCTAssertEqual(uploader.crashes.count, 2, "\(name): the JS error and the native crash, got \(messages)")
            XCTAssertTrue(messages.contains(jsMessage), "\(name): the held JS error is sent")
            XCTAssertTrue(messages.contains { $0.hasPrefix("SIGSEGV") }, "\(name): the native crash is a signal crash, got \(messages)")
            XCTAssertTrue(store.copies().isEmpty, name)
            XCTAssertTrue(store.jsFatals().isEmpty, name)
        }
    }

    /// RED-now. The same race when the JS fatal's live send was delivered: the native SIGSEGV report is
    /// not the fatal's own, so it is not dropped as such — it is sent, as a signal crash.
    func test_aSegfaultCarryingTheFatalsSections_isSent_whenTheFatalWasDeliveredLive() throws {
        let reports: [(String, Data)] = [
            ("bridge", try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription, signal: "SIGSEGV")),
            ("bridgeless", try bridgelessFatalReportData(sessionId: "S1", signal: "SIGSEGV")),
        ]
        for (name, data) in reports {
            let store = CrashDeliveryStore.temporary()
            self.store(try heldFatal(liveDelivered: true), in: store)
            try leaveCrash(in: store, data: data)

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

            let messages = uploader.crashes.compactMap { value($0, .errorContext, .errorMessage) as? String }
            XCTAssertEqual(uploader.crashes.count, 1, "\(name): the native crash, got \(messages)")
            XCTAssertTrue(messages.first?.hasPrefix("SIGSEGV") == true, "\(name): sent as a signal crash, got \(messages)")
            XCTAssertTrue(store.copies().isEmpty, name)
            XCTAssertTrue(store.jsFatals().isEmpty, name)
        }
    }

    /// Every shape React Native gives the description, on the bridge and bridgeless, names the fatal.
    func test_aFatalsNativeReport_isRecognisedInEveryShapeReactNativeGivesIt() throws {
        let long = String(repeating: "a long message ", count: 20)
        let hebrew = String(repeating: "הזמנה נכשלה ", count: 20)
        let reports: [(String, String, Data)] = [
            ("JS engine and stack", jsMessage, try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription)),
            ("component stack", jsMessage, try reactNativeFatalReportData(
                sessionId: "S1", description: "Unhandled JS Exception: TypeError: \(jsMessage)\n\nThis error is located at:\n    in App, stack:\nx@1:1")),
            ("a message that already starts with its name", "TypeError: \(jsMessage)", try reactNativeFatalReportData(
                sessionId: "S1", description: jsFatalDescription)),
            ("cut at 175 characters", long, try reactNativeFatalReportData(
                sessionId: "S1", description: reactNativeReason(name: "TypeError", message: long))),
            ("bridgeless", jsMessage, try bridgelessFatalReportData(sessionId: "S1")),
            ("bridgeless, cut at 175 characters", long, try bridgelessFatalReportData(
                sessionId: "S1", what: bridgelessWhat(reason: reactNativeReason(name: "TypeError", message: long)))),
            ("bridgeless, cut by the bytes kept", hebrew, try bridgelessFatalReportData(
                sessionId: "S1", what: bridgelessWhat(reason: reactNativeReason(name: "Error", message: hebrew)))),
        ]
        for (name, heldMessage, data) in reports {
            let store = CrashDeliveryStore.temporary()
            self.store(try heldFatal(liveDelivered: true, message: heldMessage,
                                     errorType: name.contains("bytes") ? "Error" : "TypeError"), in: store)
            try leaveCrash(in: store, data: data)

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

            XCTAssertTrue(uploader.crashes.isEmpty, name)
            XCTAssertTrue(store.copies().isEmpty, name)
            XCTAssertTrue(store.jsFatals().isEmpty, name)
        }
    }

    /// A fatal delivered live whose process survived it, then ended in a native report of another
    /// error: that report is sent, never taken for the fatal's.
    func test_aReportOfAnotherErrorFromTheFatalsProcess_isSent() throws {
        let long = String(repeating: "a long message ", count: 20)
        let reports: [(String, HeldJsFatal, Data, String)] = [
            ("a native RCTFatal", try heldFatal(liveDelivered: true), try reactNativeFatalReportData(
                sessionId: "S1", description: "Invariant Violation: No view found for tag 12"), "RCTFatalException: Invariant"),
            ("another JS fatal", try heldFatal(liveDelivered: true), try reactNativeFatalReportData(
                sessionId: "S1", description: "Unhandled JS Exception: ReferenceError: cart is not defined, stack:\nx@1:1"),
             "RCTFatalException: Unhandled JS Exception: ReferenceError"),
            ("a message the fatal's only starts", try heldFatal(liveDelivered: true), try reactNativeFatalReportData(
                sessionId: "S1", description: "Unhandled JS Exception: TypeError: \(jsMessage)ality, stack:\nx@1:1"),
             "RCTFatalException: Unhandled JS Exception: TypeError"),
            ("a bridge message the fatal's only continues", try heldFatal(liveDelivered: true, message: long), try reactNativeFatalReportData(
                sessionId: "S1", description: "Unhandled JS Exception: TypeError: \(long.prefix(60))"),
             "RCTFatalException: Unhandled JS Exception: TypeError"),
            ("a bridgeless app's other JS fatal", try heldFatal(liveDelivered: true), try bridgelessFatalReportData(
                sessionId: "S1", what: bridgelessWhat(reason: reactNativeReason(name: "ReferenceError", message: "cart"))),
             "facebook::jsi::JSError: Exception in HostFunction"),
            ("a fatal with no message", try heldFatal(liveDelivered: true, message: ""), try reactNativeFatalReportData(
                sessionId: "S1", description: "Unhandled JS Exception: TypeError: , stack:\nx@1:1"),
             "RCTFatalException: Unhandled JS Exception: TypeError"),
        ]
        for (name, fatal, data, sentMessage) in reports {
            let store = CrashDeliveryStore.temporary()
            self.store(fatal, in: store)
            try leaveCrash(in: store, data: data)

            let uploader = SwitchableUploader()
            try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

            XCTAssertEqual(uploader.crashes.count, 1, name)
            let sent = try XCTUnwrap(uploader.crashes.first.flatMap { value($0, .errorContext, .errorMessage) as? String }, name)
            XCTAssertTrue(sent.hasPrefix(sentMessage), "\(name): sent \(sent)")
            XCTAssertTrue(store.copies().isEmpty, name)
            XCTAssertTrue(store.jsFatals().isEmpty, name)
        }
    }

    /// A fatal the handler survived (a debug build) with no report: sent by the next launch, alone.
    func test_aHeldFatalWithNoNativeReport_isSentAlone() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.map { value($0, .errorContext, .errorMessage) as? String }, [jsMessage])
    }

    func test_aFatalTheRunningProcessHeld_waitsForTheNextLaunch() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader, process: thisProcess)

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertEqual(store.jsFatals().count, 1)
    }

    /// A report that cannot be read yet does not hold the fatal back: its own report was found.
    func test_aReportThatCannotBeReadYet_doesNotDelayAFatalWhoseReportWasFound() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)
        try leaveCrash(in: store, data: try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription))
        let locked = store.copiesDirectory.appendingPathComponent("locked.plcrash")
        try liveReportData(sessionId: "S0").write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)
        XCTAssertEqual(uploader.crashes.map { value($0, .errorContext, .errorMessage) as? String }, [jsMessage])
        XCTAssertEqual(store.copies().map(\.lastPathComponent), [locked.lastPathComponent])
    }

    /// The fatal's own report turns up a launch later — after the fatal was recorded, before it was
    /// delivered: the report is dropped then.
    func test_aNativeReportThatTurnsUpLater_isDroppedWhileItsFatalWaits() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)
        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: failing)
        XCTAssertEqual(store.jsFatals().count, 1)

        try leaveCrash(in: store, data: try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription))
        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: uploader)
        XCTAssertEqual(uploader.crashes.map { value($0, .errorContext, .errorMessage) as? String }, [jsMessage])
        XCTAssertTrue(store.copies().isEmpty)
    }

    /// Held fatals share the crashes' schedule; the native report is not sent in the meantime.
    func test_anUndeliveredHeldFatal_isSentByALaterLaunch_andItsReportNever() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)
        try leaveCrash(in: store, data: try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription))

        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: failing)
        XCTAssertEqual(failing.crashes.count, 3, "0 s, +30 s and +2 min")
        XCTAssertEqual(store.jsFatals().count, 1)
        XCTAssertTrue(store.copies().isEmpty)

        let delivering = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S2"), uploader: delivering)
        XCTAssertEqual(delivering.crashes.map { value($0, .errorContext, .errorMessage) as? String }, [jsMessage])
        XCTAssertEqual(value(try XCTUnwrap(delivering.crashes.first), .sessionContext, .sessionId) as? String, "S1")
        XCTAssertTrue(store.jsFatals().isEmpty)
    }

    /// With no record of the crashed session the fatal cannot be attributed; its report still can be.
    func test_aFatalWhoseSessionLeftNoRecord_isDropped_andItsReportSent() throws {
        let store = CrashDeliveryStore.temporary()
        let fatal = HeldJsFatal(crashId: HeldJsFatal.crashIdPrefix + "x", process: try XCTUnwrap(thisProcess),
                                crashTime: Date(), session: .init(id: "never-adopted", creationDate: nil, sampledIn: true),
                                fields: ErrorFields(domain: "", message: jsMessage, isCrash: true))
        self.store(fatal, in: store)
        try leaveCrash(in: store, data: try reactNativeFatalReportData(sessionId: "S1", description: jsFatalDescription))

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.map { value($0, .errorContext, .exceptionType) as? String }, ["SIGABRT"])
        XCTAssertTrue(store.jsFatals().isEmpty)
    }

    func test_withErrorsSwitchedOff_aHeldFatalIsNeitherSentNorKept() throws {
        let store = CrashDeliveryStore.temporary()
        self.store(try heldFatal(), in: store)

        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader, instrumentations: [.errors: false])

        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertTrue(store.jsFatals().isEmpty)
    }

    func test_onlyTheNewestTenHeldFatals_areSent() throws {
        let store = CrashDeliveryStore.temporary()
        for minutes in 1...12 {
            self.store(try heldFatal(crashTime: Date(timeIntervalSinceNow: TimeInterval(-60 * minutes))), in: store)
        }
        let uploader = SwitchableUploader()
        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader)

        XCTAssertEqual(uploader.crashes.count, CrashDeliveryStore.maxPerKind)
        XCTAssertTrue(store.jsFatals().isEmpty)
    }
}

// MARK: - Through a hybrid beforeSend

/// With a wrapper `beforeSend` set, a stored crash is handed to it, and is sent, kept or deleted by
/// what comes back; a React Native fatal takes the same round trip at crash time.
extension CrashRecoveryAcrossLaunchesTests {

    private var reactNative: SdkFramework { .reactNative(version: "0.19.1") }

    private func errorMessage(_ crash: [String: Any]) -> String? {
        value(crash, .errorContext, .errorMessage) as? String
    }

    func test_hybrid_aStoredCrashHandedBack_isSentAsItCameBack_andItsFileDeleted() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let uploader = SwitchableUploader()
        let wrapper = HybridBeforeSend { event in
            guard HybridBeforeSend.isCrash(event),
                  var text = event[Keys.text.rawValue] as? [String: Any],
                  var cxRum = text[Keys.cxRum.rawValue] as? [String: Any],
                  var errorContext = cxRum[Keys.errorContext.rawValue] as? [String: Any] else { return event }
            errorContext[Keys.errorMessage.rawValue] = "edited by beforeSend"
            cxRum[Keys.errorContext.rawValue] = errorContext
            text[Keys.cxRum.rawValue] = cxRum
            return event.merging([Keys.text.rawValue: text]) { _, edited in edited }
        }

        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader,
                   framework: reactNative, hybrid: wrapper)

        XCTAssertEqual(wrapper.handedCrashes.count, 1, "the crash went through beforeSend")
        XCTAssertEqual(uploader.crashes.map(errorMessage), ["edited by beforeSend"])
        XCTAssertEqual(value(try XCTUnwrap(uploader.crashes.first), .sessionContext, .sessionId) as? String, "S1")
        XCTAssertTrue(store.copies().isEmpty, "a delivered crash's copy is deleted")
        XCTAssertNil(store.record(for: crash.crashId))
    }

    /// A retry rebuilds the span, so beforeSend gets the same crash again under a new span id.
    func test_hybrid_aReturnedCrashWhoseUploadFails_isKept_andHandedOverAgainOnEachRetry() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let failing = SwitchableUploader()
        failing.result = SwitchableUploader.serverError
        let wrapper = HybridBeforeSend(answer: HybridBeforeSend.keepingEverything)

        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: failing,
                   framework: reactNative, hybrid: wrapper)

        XCTAssertEqual(failing.crashes.count, 3, "0 s, +30 s and +2 min")
        let spanIds = wrapper.handedCrashes.compactMap(CoralogixExporter.spanId)
        XCTAssertEqual(spanIds.count, 3, "handed over before each send")
        XCTAssertEqual(Set(spanIds).count, 3, "under a new span id each time")
        XCTAssertEqual(store.copies().count, 1, "an undelivered crash is kept")
        XCTAssertEqual(store.record(for: crash.crashId)?.failedUploads, 3)
    }

    func test_hybrid_aReturnedCrashTheBackendRefusesForGood_isDeleted() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let refusing = SwitchableUploader()
        refusing.result = SpanUploadResult(disposition: .permanentReject, httpStatus: 400, retryAfter: nil,
                                           countsAsFailedUpload: false)

        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: refusing, framework: reactNative,
                   hybrid: HybridBeforeSend(answer: HybridBeforeSend.keepingEverything))

        XCTAssertEqual(refusing.crashes.count, 1, "sent once, and not retried")
        XCTAssertTrue(store.copies().isEmpty, "sending it again cannot succeed")
        XCTAssertNil(store.record(for: crash.crashId))
    }

    func test_hybrid_aCrashBeforeSendDropped_isDeleted_andNothingOfItIsUploaded() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let uploader = SwitchableUploader()
        let wrapper = HybridBeforeSend(answer: HybridBeforeSend.droppingCrashes)

        try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader,
                   framework: reactNative, hybrid: wrapper)

        XCTAssertEqual(wrapper.handedCrashes.count, 1, "precondition: the crash was handed over, and its mark came back")
        XCTAssertTrue(uploader.crashes.isEmpty)
        XCTAssertFalse(uploader.events.contains { $0[Keys.beforeSendDropped.rawValue] != nil }, "the mark is not an event")
        XCTAssertTrue(store.copies().isEmpty, "the customer dropped it: finished with")
        XCTAssertNil(store.record(for: crash.crashId))
    }

    /// A crash that does not come back (a wrapper that drops it sends no mark) is counted as a failed
    /// upload and the pass goes on: the crash behind it is handed over on the same launch.
    func test_hybrid_aCrashThatNeverComesBack_isCountedAsAFailedUpload_andTheNextIsHandedOver() throws {
        let store = CrashDeliveryStore.temporary()
        var crashIds: [String] = []
        for session in ["S1", "S2"] {
            let crash = try leaveCrash(in: store, sessionId: session)
            store.save(.fixture(crashId: crash.crashId, sessionId: session, crashTime: crash.crashTime ?? Date(),
                                counters: sessionRecord(of: session)))
            crashIds.append(crash.crashId)
        }
        let uploader = SwitchableUploader()
        let silent = HybridBeforeSend()

        let sdk = try launch(store: store, uploader: uploader, framework: reactNative, hybrid: silent)

        XCTAssertEqual(silent.handedCrashes.count, 2, "the crash behind it is handed over on this launch too")
        XCTAssertTrue(uploader.crashes.isEmpty, "nothing is uploaded that did not come back")
        XCTAssertEqual(store.copies().count, 2, "kept: either may still come back")
        XCTAssertEqual(crashIds.map { store.record(for: $0)?.failedUploads }, [1, 1])
        XCTAssertEqual(crashIds.filter { sdk.isAwaitingHybridBeforeSend(crashId: $0) }.count, 2,
                       "both crashes handed over are still expected back")

        let delivering = SwitchableUploader()
        try launch(store: store, uploader: delivering, framework: reactNative,
                   hybrid: HybridBeforeSend(answer: HybridBeforeSend.keepingEverything))
        XCTAssertEqual(delivering.crashes.count, 2, "the next launch hands both over again")
        XCTAssertTrue(store.copies().isEmpty)
    }

    /// The hand-over outlives the pass that gave up on it: a late answer still sends the crash, and
    /// a delivery still deletes its file.
    func test_hybrid_aCrashThatComesBackAfterThePassEnded_isStillSent_andItsFileDeleted() throws {
        let store = CrashDeliveryStore.temporary()
        let crash = try leaveCrash(in: store, sessionId: "S1")
        let uploader = SwitchableUploader()
        let silent = HybridBeforeSend()
        let sdk = try launch(store: store, lastSession: sessionRecord(of: "S1"), uploader: uploader,
                             framework: reactNative, hybrid: silent)
        XCTAssertEqual(store.copies().count, 1, "precondition: the pass ended with the crash still out")

        sdk.sendBeforeSendData(silent.handedCrashes)
        try XCTUnwrap(sdk.coralogixExporter).waitForStoredCrashUploads()
        sdk.crashDeliveryScheduler.waitUntilSettled()

        XCTAssertEqual(uploader.crashes.count, 1)
        XCTAssertTrue(store.copies().isEmpty)
        XCTAssertNil(store.record(for: crash.crashId))
    }

    // MARK: React Native fatals

    private func reportFatal(through sdk: CoralogixRum) {
        sdk.reportError(message: jsMessage, stackTrace: [], errorType: "TypeError", isCrash: true, source: "crash")
        sdk.flush()
    }

    private func keptFatalIsSettled(in store: CrashDeliveryStore) -> XCTestExpectation {
        expectation(for: NSPredicate { _, _ in (try? self.keptFatal(in: store))?.liveDelivered == true }, evaluatedWith: nil)
    }

    func test_hybrid_reactNativesFatal_goesToBeforeSend_andItsDeliveryIsRecordedWhenItComesBack() throws {
        let store = CrashDeliveryStore.temporary()
        let uploader = SwitchableUploader()
        let wrapper = HybridBeforeSend(answer: HybridBeforeSend.keepingEverything)
        let sdk = try launch(store: store, uploader: uploader, framework: reactNative, hybrid: wrapper,
                             process: thisProcess)

        let delivered = keptFatalIsSettled(in: store)
        reportFatal(through: sdk)
        wait(for: [delivered], timeout: 10)

        XCTAssertEqual(wrapper.handedCrashes.count, 1, "the fatal went through beforeSend")
        XCTAssertEqual(uploader.crashes.map(errorMessage), [jsMessage])
    }

    func test_hybrid_aFatalThatNeverComesBack_isNotSent_andIsHandedOverAgainByTheNextLaunch() throws {
        let store = CrashDeliveryStore.temporary()
        let uploader = SwitchableUploader()
        let silent = HybridBeforeSend()
        let sdk = try launch(store: store, uploader: uploader, framework: reactNative, hybrid: silent,
                             process: thisProcess)

        let handed = expectation(for: NSPredicate { _, _ in !silent.handedCrashes.isEmpty }, evaluatedWith: nil)
        reportFatal(through: sdk)
        wait(for: [handed], timeout: 10)

        XCTAssertTrue(uploader.crashes.isEmpty, "nothing is uploaded that did not come back")
        XCTAssertNil(try keptFatal(in: store).liveDelivered, "kept, undelivered, for the next launch")

        let next = SwitchableUploader()
        let wrapper = HybridBeforeSend(answer: HybridBeforeSend.keepingEverything)
        try launch(store: store, uploader: next, framework: reactNative, hybrid: wrapper)
        XCTAssertEqual(wrapper.handedCrashes.count, 1, "the next launch hands it over again")
        XCTAssertEqual(next.crashes.map(errorMessage), [jsMessage])
        XCTAssertTrue(store.jsFatals().isEmpty)
    }

    /// The drop is noted in the fatal's file, which stays: the next launch needs it to remove the
    /// native report the same process left, and then has nothing to hand over.
    func test_hybrid_aFatalBeforeSendDroppedAtCrashTime_isNeverSent_andItsNativeReportIsStillRemoved() throws {
        let store = CrashDeliveryStore.temporary()
        let uploader = SwitchableUploader()
        let sdk = try launch(store: store, uploader: uploader, framework: reactNative,
                             hybrid: HybridBeforeSend(answer: HybridBeforeSend.droppingCrashes), process: thisProcess)

        let settled = keptFatalIsSettled(in: store)
        reportFatal(through: sdk)
        wait(for: [settled], timeout: 10)
        XCTAssertTrue(uploader.crashes.isEmpty, "a dropped fatal is not uploaded")
        let fatal = try keptFatal(in: store)

        try leaveCrash(in: store, data: try reactNativeFatalReportData(sessionId: fatal.session.id,
                                                                         description: jsFatalDescription))
        let next = SwitchableUploader()
        let wrapper = HybridBeforeSend(answer: HybridBeforeSend.keepingEverything)
        try launch(store: store, uploader: next, framework: reactNative, hybrid: wrapper)

        XCTAssertTrue(wrapper.handedCrashes.isEmpty, "neither the fatal nor its native report is handed over")
        XCTAssertTrue(next.crashes.isEmpty)
        XCTAssertTrue(store.copies().isEmpty, "the native report of the fatal's process is removed")
        XCTAssertTrue(store.jsFatals().isEmpty)
    }
}

// MARK: - Telling a JS fatal's native report apart

final class JsFatalNamingTests: XCTestCase {

    private let head = "TypeError: " + String(repeating: "x", count: 40)

    private func starts(_ described: String, mayEndCut: Bool = false) -> Bool {
        HeldJsFatal.head(head, startsDescription: described, mayEndCut: mayEndCut)
    }

    func test_theWholeHead_isFollowedByWhatReactNativeAppends_orItsCut() {
        XCTAssertTrue(starts(head))
        XCTAssertTrue(starts(head + ", js engine: hermes, stack:\nx@1:1"))
        XCTAssertTrue(starts(head + "\n\nThis error is located at:"))
        XCTAssertTrue(starts(head + "..., stack:\nx@1:1"))
        XCTAssertFalse(starts(head + "y, stack:\nx@1:1"), "another message the head only starts")
        XCTAssertFalse(starts(head + " and more"), "another message the head only starts")
    }

    func test_aDescriptionCutInsideTheHead_namesIt_whenItKeepsEnough() {
        let shared = HeldJsFatal.minimumCutHead
        let kept = String(head.unicodeScalars.prefix(shared))
        let tooLittle = String(head.unicodeScalars.prefix(shared - 1))
        XCTAssertTrue(starts(kept + "..., stack:\nx@1:1"))
        XCTAssertFalse(starts(tooLittle + "..., stack:\nx@1:1"))
        XCTAssertFalse(starts(kept + "y, stack:\nx@1:1"), "shares enough, then goes another way")
    }

    func test_aDescriptionEndingInsideTheHead_namesIt_onlyWhereBytesCanCutIt() {
        let kept = String(head.unicodeScalars.prefix(HeldJsFatal.minimumCutHead + 4))
        XCTAssertTrue(starts(kept, mayEndCut: true), "a C++ exception's message, kept to a number of bytes")
        XCTAssertFalse(starts(kept, mayEndCut: false), "the bridge's reason always goes on: another, shorter error")
    }

    func test_isNamedBy_triesTheMessage_andTheNameWithIt_neverAnEmptyMessage() {
        func fatal(_ message: String, _ type: String?) -> HeldJsFatal {
            HeldJsFatal(crashId: "jsfatal-1", process: .init(pid: 1, startSecond: 1), crashTime: Date(),
                        session: .init(id: "S1", creationDate: nil, sampledIn: true),
                        fields: ErrorFields(domain: "", message: message, isCrash: true, errorType: type))
        }
        func report(_ described: String?) -> MappedCrash {
            MappedCrash(crashId: "c", crashTime: nil, kind: .rnFatal, exceptionType: "SIGABRT", errorMessage: "",
                        processName: nil, applicationIdentifier: nil, pid: 1, threadsJSON: "[]",
                        triggeredByThread: nil, baseAddress: nil, arch: nil, context: nil, jsFatalDescription: described)
        }
        let described = "TypeError: boom, stack:\nx@1:1"
        XCTAssertTrue(fatal("boom", "TypeError").isNamed(by: report(described)))
        XCTAssertTrue(fatal("TypeError: boom", "TypeError").isNamed(by: report(described)))
        XCTAssertTrue(fatal("boom, stack", "").isNamed(by: report("boom, stack, stack:\nx@1:1")), "no name")
        XCTAssertFalse(fatal("boom", nil).isNamed(by: report(described)), "RN put a name the fatal does not carry")
        XCTAssertFalse(fatal("", "TypeError").isNamed(by: report("TypeError: , stack:\nx@1:1")))
        XCTAssertFalse(fatal("boom", "TypeError").isNamed(by: report(nil)), "not a JS fatal's report")
    }
}

// MARK: - The hang marker while the app runs

final class FatalHangWatchTests: XCTestCase {

    private final class Observer: HangObserving {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
        func hangDetected(at date: Date, threads: String?) { lock.lock(); _calls.append("detected"); lock.unlock() }
        func hangEnded() { lock.lock(); _calls.append("ended"); lock.unlock() }
    }

    func test_theMarker_isWrittenAtDetection_andClearedWhenMainAnswers() throws {
        let store = CrashDeliveryStore.temporary()
        let watch = FatalHangWatch(store: store) { .init(id: "S1", creationDate: 1, sampledIn: true) }

        watch.hangDetected(at: Date(timeIntervalSince1970: 1_700_000_000), threads: "[]")

        let marker = try XCTUnwrap(store.hangMarker())
        XCTAssertEqual(marker.session?.id, "S1")
        XCTAssertEqual(marker.pid, getpid())
        XCTAssertEqual(marker.threads, "[]")
        XCTAssertFalse(marker.liveDelivered)

        watch.hangEnded()
        XCTAssertNil(store.hangMarker())
    }

    func test_theWatchdog_tellsTheObserverOfAReportedHang_andOfItsEnd() {
        let main = DispatchQueue(label: "hang-watch.main")
        let observer = Observer()
        let detector = ANRDetector(threshold: 0.5, pollInterval: 0.05, mainQueue: main, isDebuggerAttached: { false },
                                   captureThreads: { nil }, notificationCenter: NotificationCenter(),
                                   hangObserver: observer)
        detector.startMonitoring()
        defer { detector.stopMonitoring() }
        Thread.sleep(forTimeInterval: 0.2)

        main.async { Thread.sleep(forTimeInterval: 1.0) }
        main.sync {}
        Thread.sleep(forTimeInterval: 0.2)

        XCTAssertEqual(observer.calls, ["detected", "ended"])
    }

    /// Stopped (shutdown, re-init) during a hang it reported, the watchdog still ends that hang
    /// once the main thread answers, so the next launch does not take it for a fatal one.
    func test_stoppedDuringAReportedHang_theHangStillEndsWhenMainAnswers() {
        let main = DispatchQueue(label: "hang-watch.main")
        let observer = Observer()
        let detector = ANRDetector(threshold: 0.5, pollInterval: 0.05, mainQueue: main, isDebuggerAttached: { false },
                                   captureThreads: { nil }, notificationCenter: NotificationCenter(),
                                   hangObserver: observer)
        detector.startMonitoring()
        Thread.sleep(forTimeInterval: 0.2)

        main.async { Thread.sleep(forTimeInterval: 1.0) }
        Thread.sleep(forTimeInterval: 0.8)
        detector.stopMonitoring()
        XCTAssertEqual(observer.calls, ["detected"])
        main.sync {}
        Thread.sleep(forTimeInterval: 0.1)

        XCTAssertEqual(observer.calls.first, "detected")
        XCTAssertEqual(observer.calls.last, "ended")
    }

    func test_aHangUnderADebugger_leavesNoMarker() {
        let main = DispatchQueue(label: "hang-watch.main")
        let observer = Observer()
        let detector = ANRDetector(threshold: 0.5, pollInterval: 0.05, mainQueue: main, isDebuggerAttached: { true },
                                   captureThreads: { nil }, notificationCenter: NotificationCenter(),
                                   hangObserver: observer)
        detector.startMonitoring()
        defer { detector.stopMonitoring() }
        Thread.sleep(forTimeInterval: 0.2)

        main.async { Thread.sleep(forTimeInterval: 1.0) }
        main.sync {}
        Thread.sleep(forTimeInterval: 0.2)

        XCTAssertTrue(observer.calls.isEmpty)
    }

    /// The hang's own event is matched to its delivery by span id, so a delivered ANR is not
    /// reported a second time if the process then ends during the hang.
    func test_theHangsOwnEvent_delivered_marksTheMarker_andRefused_doesNot() throws {
        for (result, delivered) in [(SpanUploadResult.delivered, true), (SpanUploadResult.permanentReject, false)] {
            let store = CrashDeliveryStore.temporary()
            let sdk = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []))
            defer { sdk.shutdown() }
            let exporter = try XCTUnwrap(sdk.coralogixExporter)
            exporter.spanUploader = FixedUploader(result: result)
            let watch = FatalHangWatch(store: store) { .init(id: "S1", creationDate: 1, sampledIn: true) }
            watch.hangDetected(at: Date(), threads: nil)

            let span = sdk.makeSpan(event: .error, source: .code, severity: .error)
            span.setAttribute(key: Keys.errorType.rawValue, value: "ANR")
            span.setAttribute(key: Keys.errorMessage.rawValue, value: "Application Not Responding for at least 1000 ms.")
            let answered = expectation(description: "answered")
            watch.awaitDelivery(ofSpan: span.context.spanId.hexString, through: exporter)
            exporter.awaitLiveDelivery(spanId: "unrelated", copy: .untilDelivered) { _ in }
            span.end()
            sdk.flush { answered.fulfill() }
            wait(for: [answered], timeout: 10)

            XCTAssertEqual(store.hangMarker()?.liveDelivered, delivered, "upload \(result.disposition)")
        }
    }
}

final class CustomSessionManagerCrashContextTests: XCTestCase {
    /// A SessionManager the host app passes in still names its session in every crash report.
    func test_aSessionManagerPassedIn_writesItsSessionIntoTheCrashContext() throws {
        let saved = CRXCrashContext.sections
        defer {
            for (name, value) in saved { CRXCrashContext.setSection(name, value: value as? [String: Any]) }
        }
        let manager = SessionManager()
        let sdk = CoralogixRum(options: makeSamplingOptions(sampleRate: 100, exclude: []), sessionManager: manager)
        defer { sdk.shutdown() }

        let session = try XCTUnwrap(CRXCrashContext.sections[Keys.crashContextSession.rawValue] as? [String: Any])
        XCTAssertEqual(session[Keys.sessionId.rawValue] as? String, manager.sessionMetadata?.sessionId)
    }
}

private final class FixedUploader: SpanUploading {
    let result: SpanUploadResult
    init(result: SpanUploadResult) { self.result = result }
    func upload(_ spans: [[String: Any]], endPoint: String, kind: SpanUploadKind) -> SpanUploadResult { result }
}
