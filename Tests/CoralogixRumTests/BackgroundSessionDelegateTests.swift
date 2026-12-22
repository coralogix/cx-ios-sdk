import XCTest
@testable import Coralogix

/// A background URLSession rejects a task-level delegate with an Objective-C exception, which
/// aborts the host app. A delegate-less background session (as AppsFlyer uses for its uninstall
/// registration) must therefore get no FakeDelegate, while an ordinary delegate-less session still does.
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
            delegateClassesToInstrument: []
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
}
