//
//  SessionSamplingGateTests.swift
//
//  The session's sampling answer is its own roll, and it follows the roll across rotation in
//  both directions rather than being latched at init.
//

import XCTest
@testable import Coralogix

final class SessionSamplingGateTests: XCTestCase {

    private var rum: CoralogixRum?

    override func setUpWithError() throws {
        try super.setUpWithError()
        CoralogixRum.isInitialized = false
    }

    override func tearDownWithError() throws {
        rum?.shutdown()
        rum = nil
        CoralogixRum.isInitialized = false
        CoralogixRum.resetCustomTracerIssuanceForTesting()
        try super.tearDownWithError()
    }

    private func makeRum(sampleRate: Int) throws -> CoralogixRum {
        let rum = CoralogixRum(options: makeSamplingOptions(sampleRate: sampleRate, exclude: []))
        self.rum = rum
        let exporter = try XCTUnwrap(rum.coralogixExporter, "A sampled-out session still initializes.")
        exporter.spanUploader = SamplingMockSpanUploader()
        return rum
    }

    func testSampledOutSession_answersSampledOut() throws {
        let rum = try makeRum(sampleRate: 0)
        XCTAssertFalse(try XCTUnwrap(rum.sessionManager).isSessionSampledIn)
    }

    func testSampledInSession_answersSampledIn() throws {
        let rum = try makeRum(sampleRate: 100)
        XCTAssertTrue(try XCTUnwrap(rum.sessionManager).isSessionSampledIn)
    }

    func testRotationIntoSampledIn_flipsTheAnswer() throws {
        let rum = try makeRum(sampleRate: 0)
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        XCTAssertFalse(try XCTUnwrap(rum.sessionManager).isSessionSampledIn, "Precondition: the first roll was sampled out.")

        sessionManager.samplingRoller = { true }
        rum.createNewSession()

        XCTAssertTrue(try XCTUnwrap(rum.sessionManager).isSessionSampledIn,
                      "a rotation that rolls sampled in must report sampled in again")
    }

    func testRotationIntoSampledOut_flipsTheAnswer() throws {
        let rum = try makeRum(sampleRate: 100)
        let sessionManager = try XCTUnwrap(rum.sessionManager)
        XCTAssertTrue(try XCTUnwrap(rum.sessionManager).isSessionSampledIn, "Precondition: the first roll was sampled in.")

        sessionManager.samplingRoller = { false }
        rum.createNewSession()

        XCTAssertFalse(try XCTUnwrap(rum.sessionManager).isSessionSampledIn,
                       "a rotation that rolls sampled out must report sampled out")
    }
}
