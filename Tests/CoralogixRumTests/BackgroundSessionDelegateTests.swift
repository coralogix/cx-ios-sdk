import XCTest
@testable import Coralogix

/// A background URLSession rejects a task-level delegate with an Objective-C exception, which
/// aborts the host app, and without a session delegate its tasks report completion to no one.
/// A delegate-less background session (as AppsFlyer uses for its uninstall registration) must
/// therefore get no FakeDelegate and no span, while an ordinary delegate-less session gets both.
@available(macOS 12.0, iOS 15.0, tvOS 15.0, watchOS 8.0, *)
final class BackgroundSessionDelegateTests: XCTestCase {
    private var instrumentation: URLSessionInstrumentation?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = URLSessionInstrumentationConfiguration(
            shouldRecordPayload: { _ in false },
            shouldInstrument: { _ in true },
            shouldInjectTracingHeaders: { _ in false },
            createdRequest: { _, _ in },
            receivedResponse: { _, _, _, _ in },
            receivedError: { _, _, _, _ in },
            delegateClassesToInstrument: [],
            tracer: TracerProviderSdk().get(instrumentationName: "BackgroundSessionDelegateTests")
        )
        instrumentation = URLSessionInstrumentation(configuration: config)
    }

    override func tearDownWithError() throws {
        instrumentation = nil
        try super.tearDownWithError()
    }

    func test_delegatelessBackgroundSession_taskGetsNoFakeDelegate() throws {
        let session = URLSession(configuration: .background(withIdentifier: "cx.test.\(UUID().uuidString)"))
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://example.com/register"))

        let task = session.downloadTask(with: URLRequest(url: url))
        defer { task.cancel() }

        XCTAssertNil(task.delegate)
    }

    func test_delegatelessDefaultSession_taskGetsFakeDelegate() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://example.com/data"))

        let task = session.downloadTask(with: URLRequest(url: url))
        defer { task.cancel() }

        XCTAssertTrue(task.delegate is FakeDelegate)
    }

    func test_delegatelessBackgroundSession_resumedTaskStartsNoSpan() throws {
        let session = URLSession(configuration: .background(withIdentifier: "cx.test.\(UUID().uuidString)"))
        defer { session.invalidateAndCancel() }
        let url = try uniqueURL()

        let task = session.downloadTask(with: URLRequest(url: url))
        task.resume()
        defer { task.cancel() }

        XCTAssertEqual(runningSpanCount(for: url), 0)
    }

    func test_delegatelessBackgroundSession_uploadFromFileStartsNoSpan() throws {
        let session = URLSession(configuration: .background(withIdentifier: "cx.test.\(UUID().uuidString)"))
        defer { session.invalidateAndCancel() }
        let url = try uniqueURL()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("token".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"

        let task = session.uploadTask(with: request, fromFile: file)
        task.resume()
        defer { task.cancel() }

        XCTAssertEqual(runningSpanCount(for: url), 0)
    }

    func test_delegatelessDefaultSession_taskStartsSpan() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try uniqueURL()

        let task = session.downloadTask(with: URLRequest(url: url))
        defer { task.cancel() }

        XCTAssertEqual(runningSpanCount(for: url), 1)
    }

    private func uniqueURL() throws -> URL {
        try XCTUnwrap(URL(string: "https://example.com/\(UUID().uuidString)"))
    }

    private func runningSpanCount(for url: URL) -> Int {
        URLSessionLogger.runningSpansQueue.sync {
            URLSessionLogger.runningSpans.values
                .compactMap { ($0 as? ReadableSpan)?.toSpanData().attributes.values }
                .filter { $0.contains { $0.description.contains(url.absoluteString) } }
                .count
        }
    }
}
