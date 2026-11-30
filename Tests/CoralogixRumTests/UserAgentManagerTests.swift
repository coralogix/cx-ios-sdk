//
//  UserAgentManagerTests.swift
//  CoralogixRumTests
//

import XCTest
import UIKit
@testable import Coralogix

final class UserAgentManagerTests: XCTestCase {

    func test_format_matchesAgreedTemplate() {
        let ua = UserAgentManager.format(darwinRelease: "24.5.0", osName: "iOS", osVersion: "18.5",
                                         model: "iPhone17,1", build: "22F76")
        XCTAssertEqual(ua, "Darwin/24.5.0 (Darwin; iOS 18.5; iPhone17,1 Build/22F76)")
    }

    func test_format_keepsEmptyPartEmpty() {
        let ua = UserAgentManager.format(darwinRelease: "24.5.0", osName: "iOS", osVersion: "18.5",
                                         model: "iPhone17,1", build: "")
        XCTAssertEqual(ua, "Darwin/24.5.0 (Darwin; iOS 18.5; iPhone17,1 Build/)")
    }

    func test_modelIdentifier_onSimulator_usesSimulatedDevice() {
        let model = UserAgentManager.modelIdentifier(machine: "arm64",
                                                     environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone17,1"])
        XCTAssertEqual(model, "iPhone17,1")
    }

    func test_modelIdentifier_onDevice_usesMachine() {
        XCTAssertEqual(UserAgentManager.modelIdentifier(machine: "iPhone17,1", environment: [:]), "iPhone17,1")
    }

    func test_buildIdentifier_onSimulator_usesSimulatedRuntimeBuild() {
        let build = UserAgentManager.buildIdentifier(hostBuild: "25G342",
                                                     environment: ["SIMULATOR_RUNTIME_BUILD_VERSION": "23F77"])
        XCTAssertEqual(build, "23F77")
    }

    func test_buildIdentifier_onDevice_usesKernelBuild() {
        XCTAssertEqual(UserAgentManager.buildIdentifier(hostBuild: "22F76", environment: [:]), "22F76")
    }

    func test_build_withInjectedSimulatorEnvironment_reportsIt() {
        let ua = UserAgentManager.build(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPad14,1",
                                                      "SIMULATOR_RUNTIME_BUILD_VERSION": "23F77"])
        XCTAssertTrue(ua.hasSuffix("; iPad14,1 Build/23F77)"), ua)
    }

    func test_shared_onThisHost_isFullyPopulatedInAgreedFormat() throws {
        let ua = UserAgentManager.shared.getUserAgent()
        let regex = try NSRegularExpression(pattern: #"^Darwin/\d+(\.\d+)* \(Darwin; (\S+) (\d+(\.\d+)*); (\S+) Build/(\w+)\)$"#)
        let match = try XCTUnwrap(regex.firstMatch(in: ua, range: NSRange(ua.startIndex..., in: ua)), ua)

        let group = { (i: Int) in String(ua[Range(match.range(at: i), in: ua)!]) }
        XCTAssertEqual(group(2), UIDevice.current.systemName)
        XCTAssertEqual(group(3), UIDevice.current.systemVersion)
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        XCTAssertEqual(group(5), environment["SIMULATOR_MODEL_IDENTIFIER"])
        XCTAssertEqual(group(6), environment["SIMULATOR_RUNTIME_BUILD_VERSION"])
        #endif
    }
}
