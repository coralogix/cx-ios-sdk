//
//  GlobalTests.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 25/06/2025.
//

import XCTest
@testable import CoralogixInternal

final class GlobalTests: XCTestCase {
    override func setUp() {
        super.setUp()
    }
    
    override func tearDown() {
        super.tearDown()
    }
    
    func testOsVersionInfoIsNumericDottedVersionOfTheRunningOs() {
        let running = ProcessInfo.processInfo.operatingSystemVersion
        let reported = Global.osVersionInfo()

        XCTAssertNotNil(reported.range(of: #"^\d+\.\d+(\.\d+)?$"#, options: .regularExpression),
                        "expected major.minor[.patch], got \(reported)")
        XCTAssertTrue(reported.hasPrefix("\(running.majorVersion).\(running.minorVersion)"))
    }

    func testFormatOsVersionOmitsAZeroPatchLikeSystemVersion() {
        XCTAssertEqual(Global.formatOsVersion(OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)), "17.4")
        XCTAssertEqual(Global.formatOsVersion(OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 1)), "17.4.1")
        XCTAssertEqual(Global.formatOsVersion(OperatingSystemVersion(majorVersion: 18, minorVersion: 0, patchVersion: 0)), "18.0")
    }

    func testNormalizedOsVersionExtractsTheNumberFromTheHumanReadableForm() {
        XCTAssertEqual(Global.normalizedOsVersion("Version 17.4.1 (Build 21E236)"), "17.4.1")
        XCTAssertEqual(Global.normalizedOsVersion("Version 18.0 (Build 22A3354)"), "18.0")
    }

    func testNormalizedOsVersionKeepsAnAlreadyNumericVersion() {
        XCTAssertEqual(Global.normalizedOsVersion("17.4.1"), "17.4.1")
        XCTAssertEqual(Global.normalizedOsVersion("17.0"), "17.0")
    }

    func testNormalizedOsVersionReturnsAValueWithNoVersionUnchanged() {
        XCTAssertEqual(Global.normalizedOsVersion("unknown"), "unknown")
    }

    func testContainsMonitoredPathReturnsTrueWhenPathIsPresent() {
        let urlString = "http://127.0.0.1:8888?cxforward=https://ingress.staging.rum-ingress-coralogix.com/browser/v1beta/logs"
        XCTAssertTrue(Global.containsMonitoredPath(urlString))
    }
    
    func testContainsMonitoredPathReturnsFalseWhenNoMonitoredPathPresent() {
        let urlString = "http://127.0.0.1:8888?cxforward=https://some.other.url/notmonitored"
        XCTAssertFalse(Global.containsMonitoredPath(urlString))
    }
    
    func testContainsMonitoredPathReturnsTrueWithAlphaSessionRecordingPath() {
        let urlString = "https://example.com/browser/alpha/sessionrecording?param=value"
        XCTAssertTrue(Global.containsMonitoredPath(urlString))
    }
    
    func testContainsMonitoredPathReturnsFalseWithEmptyString() {
        let urlString = ""
        XCTAssertFalse(Global.containsMonitoredPath(urlString))
    }
    
    func testExactMatchURL() {
         let url = "https://jsonplaceholder.typicode.com/posts"
         let patterns = ["https://jsonplaceholder.typicode.com/posts"]

         let result = Global.isURLMatchesRegexPattern(string: url, regexs: patterns)
         XCTAssertTrue(result, "Expected exact match to succeed.")
     }

     func testRegexMatchWithPostsPath() {
         let url = "https://jsonplaceholder.typicode.com/posts/1"
         let patterns = [#".*/posts(/\d+)?(\?.*?)?"#]

         let result = Global.isURLMatchesRegexPattern(string: url, regexs: patterns)
         XCTAssertTrue(result, "Expected regex to match /posts/1 path.")
     }

     func testRegexMatchWithQueryString() {
         let url = "https://jsonplaceholder.typicode.com/posts/123?userId=4"
         let patterns = [#".*/posts(/\d+)?(\?.*?)?"#]

         let result = Global.isURLMatchesRegexPattern(string: url, regexs: patterns)
         XCTAssertTrue(result, "Expected regex to match /posts/123?userId=4.")
     }

     func testNoMatchWithOtherPath() {
         let url = "https://jsonplaceholder.typicode.com/comments"
         let patterns = [#".*/posts(/\d+)?(\?.*?)?"#]

         let result = Global.isURLMatchesRegexPattern(string: url, regexs: patterns)
         XCTAssertFalse(result, "Expected no match for unrelated path.")
     }

     func testInvalidRegexIsHandled() {
         let url = "https://jsonplaceholder.typicode.com/posts"
         let patterns = ["[unclosed(regex"] // Invalid pattern

         let result = Global.isURLMatchesRegexPattern(string: url, regexs: patterns)
         XCTAssertFalse(result, "Expected result to be false on invalid regex.")
     }

     func testInvalidURLInputReturnsFalse() {
         let url = "invalid-url"
         let patterns = [#".*/posts(/\d+)?(\?.*?)?"#]

         let result = Global.isURLMatchesRegexPattern(string: url, regexs: patterns)
         XCTAssertFalse(result, "Expected result to be false on invalid URL input.")
     }

    func test_modelIdentifier_onSimulator_usesSimulatedDevice() {
        let model = Global.modelIdentifier(machine: "arm64", environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone17,1"])
        XCTAssertEqual(model, "iPhone17,1")
    }

    func test_modelIdentifier_onDevice_usesMachine() {
        XCTAssertEqual(Global.modelIdentifier(machine: "iPhone17,1", environment: [:]), "iPhone17,1")
    }

    func test_identifier_reportsTheDeviceModel() {
        #if targetEnvironment(simulator)
        XCTAssertEqual(Global.identifier, ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"])
        #else
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        XCTAssertEqual(Global.identifier, machine)
        #endif
    }
}
