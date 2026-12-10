//
//  MobileSDKTests.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 28/07/2025.
//

import XCTest
@testable import Coralogix

final class MobileSDKTests: XCTestCase {
    func testSwiftFrameworkDictionary() {
        let sdk = MobileSDK(sdkFramework: .swift)
        let dict = sdk.getDictionary()
        
        XCTAssertEqual(dict[Keys.framework.rawValue] as? String, "swift")
        XCTAssertEqual(dict[Keys.sdkVersion.rawValue] as? String, Global.sdk.rawValue)
        XCTAssertEqual(dict[Keys.operatingSystem.rawValue] as? String, Global.getOs())
        XCTAssertNil(dict[Keys.nativeVersion.rawValue]) // Not present for .swift
    }
    
    func testHybridFlutterFrameworkDictionary() {
        let sdk = MobileSDK(sdkFramework: .flutter(version: "3.13.0"))
        let dict = sdk.getDictionary()
        
        XCTAssertEqual(dict[Keys.framework.rawValue] as? String, "flutter")
        XCTAssertEqual(dict[Keys.sdkVersion.rawValue] as? String, "3.13.0")
        XCTAssertEqual(dict[Keys.nativeVersion.rawValue] as? String, Global.sdk.rawValue)
        XCTAssertEqual(dict[Keys.operatingSystem.rawValue] as? String, Global.getOs())
    }
    
    func testHybridReactNativeFrameworkDictionary() {
        let sdk = MobileSDK(sdkFramework: .reactNative(version: "0.72.4"))
        let dict = sdk.getDictionary()
        
        XCTAssertEqual(dict[Keys.framework.rawValue] as? String, "react-native")
        XCTAssertEqual(dict[Keys.sdkVersion.rawValue] as? String, "0.72.4")
        XCTAssertEqual(dict[Keys.nativeVersion.rawValue] as? String, Global.sdk.rawValue)
        XCTAssertEqual(dict[Keys.operatingSystem.rawValue] as? String, Global.getOs())
    }

    // MARK: - framework_version

    func testFlutter_withFrameworkVersion_writesFrameworkVersion() {
        let dict = MobileSDK(sdkFramework: .flutter(version: "2.5.0", frameworkVersion: "3.32.0")).getDictionary()

        XCTAssertEqual(dict["framework_version"] as? String, "3.32.0")
        XCTAssertEqual(dict[Keys.sdkVersion.rawValue] as? String, "2.5.0")
        XCTAssertEqual(dict[Keys.nativeVersion.rawValue] as? String, Global.sdk.rawValue)
        XCTAssertEqual(dict[Keys.framework.rawValue] as? String, "flutter")
    }

    func testReactNative_withFrameworkVersion_writesFrameworkVersion() {
        let dict = MobileSDK(sdkFramework: .reactNative(version: "0.4.0", frameworkVersion: "0.73.8")).getDictionary()

        XCTAssertEqual(dict["framework_version"] as? String, "0.73.8")
        XCTAssertEqual(dict[Keys.sdkVersion.rawValue] as? String, "0.4.0")
        XCTAssertEqual(dict[Keys.nativeVersion.rawValue] as? String, Global.sdk.rawValue)
        XCTAssertEqual(dict[Keys.framework.rawValue] as? String, "react-native")
    }

    // Unknown is omitted, not sent as null or an empty string: the hybrid object keeps exactly
    // the fields it had before framework_version existed.
    func testHybrid_withoutFrameworkVersion_omitsTheField() {
        let hybridKeys: Set<String> = [Keys.sdkVersion.rawValue, Keys.nativeVersion.rawValue,
                                       Keys.framework.rawValue, Keys.operatingSystem.rawValue]
        let frameworks: [SdkFramework] = [.flutter(version: "2.5.0"),
                                          .reactNative(version: "0.4.0"),
                                          .flutter(version: "2.5.0", frameworkVersion: ""),
                                          .reactNative(version: "0.4.0", frameworkVersion: nil)]
        for framework in frameworks {
            XCTAssertEqual(Set(MobileSDK(sdkFramework: framework).getDictionary().keys), hybridKeys,
                           "\(framework)")
        }
    }

    func testSwift_omitsFrameworkVersion() {
        let dict = MobileSDK(sdkFramework: .swift).getDictionary()

        XCTAssertEqual(Set(dict.keys), [Keys.sdkVersion.rawValue, Keys.framework.rawValue,
                                        Keys.operatingSystem.rawValue])
    }
}
