//
//  DeviceContextTests.swift
//
//
//  Created by Coralogix DEV TEAM on 08/05/2024.
//

import XCTest
import CoralogixInternal
@testable import Coralogix

final class DeviceContextTests: XCTestCase {
    var mockSpanData: SpanDataProtocol!
    
    override func setUpWithError() throws {
        mockSpanData = MockSpanData(attributes: [
            SemanticAttributes.networkConnectionType.rawValue: AttributeValue("WiFi"),
            SemanticAttributes.networkConnectionSubtype.rawValue: AttributeValue("5G")
        ])
    }
    
    override func tearDownWithError() throws {
        mockSpanData = nil
    }
    
    func testDeviceContextInitialization() {
        // Initialize DeviceContext with mock data
        let context = DeviceContext(otel: mockSpanData)
        
        // Assert that properties are initialized correctly
        XCTAssertEqual(context.networkConnectionType, "WiFi")
        XCTAssertEqual(context.networkConnectionSubtype, "5G")
    }
    
    func testDeviceContextInitializationWithMissingAttributes() {
        // Setup mock data with missing attributes
        let mockSpanData = MockSpanData(attributes: [:])
        
        // Initialize DeviceContext
        let context = DeviceContext(otel: mockSpanData)
        
        // Assert that default values are used
        XCTAssertEqual(context.networkConnectionType, "")
        XCTAssertEqual(context.networkConnectionSubtype, "")
    }
    
    func testGetDictionary() {
        let context = DeviceContext(otel: mockSpanData)
        
        // Convert to dictionary
        let dictionary = context.getDictionary()
        
        // Assert dictionary contents
        XCTAssertEqual(dictionary[Keys.networkConnectionType.rawValue] as? String, "WiFi")
        XCTAssertEqual(dictionary[Keys.networkConnectionSubtype.rawValue] as? String, "5G")
        XCTAssertEqual(dictionary[Keys.emulator.rawValue] as? Bool, true)
        XCTAssertEqual(dictionary[Keys.device.rawValue] as? String, "iPhone")
        XCTAssertNotNil(dictionary[Keys.deviceName.rawValue] as? String)
        XCTAssertEqual(dictionary[Keys.operatingSystem.rawValue] as? String, "ios")
        XCTAssertNotNil(dictionary[Keys.osVersion.rawValue] as? String)
    }

    func test_recoveredCrash_underTheRunningOsVersion_keepsUserAgent() {
        let span = MockSpanData(attributes: [Keys.crashedOsVersion.rawValue: AttributeValue(Global.osVersionInfo())])
        XCTAssertEqual(DeviceContext(otel: span).userAgent, UserAgentManager.shared.getUserAgent())
    }

    func test_recoveredCrash_recordedByAnEarlierSdkInTheReadableForm_reportsTheNumericVersion() {
        let span = MockSpanData(attributes: [Keys.crashedOsVersion.rawValue: AttributeValue("Version 17.0 (Build 21A329)")])
        let dictionary = DeviceContext(otel: span).getDictionary()
        XCTAssertEqual(dictionary[Keys.osVersion.rawValue] as? String, "17.0")
    }

    func test_recoveredCrash_recordedByAnEarlierSdkUnderTheRunningOs_keepsUserAgent() {
        let legacy = "Version \(Global.osVersionInfo()) (Build 21E236)"
        let span = MockSpanData(attributes: [Keys.crashedOsVersion.rawValue: AttributeValue(legacy)])
        XCTAssertEqual(DeviceContext(otel: span).userAgent, UserAgentManager.shared.getUserAgent())
    }

    func test_recoveredCrash_underAnEarlierOsVersion_leavesUserAgentEmpty() {
        let span = MockSpanData(attributes: [Keys.crashedOsVersion.rawValue: AttributeValue("17.0")])
        let dictionary = DeviceContext(otel: span).getDictionary()
        XCTAssertEqual(dictionary[Keys.osVersion.rawValue] as? String, "17.0")
        XCTAssertEqual(dictionary[Keys.userAgent.rawValue] as? String, "")
    }
}
