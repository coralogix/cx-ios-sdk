//
//  SdkFrameworkTests.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 28/07/2025.
//

import XCTest
@testable import Coralogix

final class SdkFrameworkTests: XCTestCase {
    func testSwiftFrameworkProperties() {
         let framework: SdkFramework = .swift
         
         XCTAssertEqual(framework.name, "swift")
         XCTAssertTrue(framework.isNative)
         XCTAssertEqual(framework.version, Global.sdk.rawValue)
         XCTAssertEqual(framework.nativeVersion, Keys.undefined.rawValue)
     }

     func testFlutterFrameworkProperties() {
         let framework: SdkFramework = .flutter(version: "3.13.0")
         
         XCTAssertEqual(framework.name, "flutter")
         XCTAssertFalse(framework.isNative)
         XCTAssertEqual(framework.version, "3.13.0")
         XCTAssertEqual(framework.nativeVersion, Global.sdk.rawValue)
     }

     func testReactNativeFrameworkProperties() {
         let framework: SdkFramework = .reactNative(version: "0.72.4")
         
         XCTAssertEqual(framework.name, "react-native")
         XCTAssertFalse(framework.isNative)
         XCTAssertEqual(framework.version, "0.72.4")
         XCTAssertEqual(framework.nativeVersion, Global.sdk.rawValue)
     }

    // MARK: - frameworkVersion

    func testFlutter_frameworkVersion_isKeptApartFromThePluginVersion() {
        let framework: SdkFramework = .flutter(version: "2.5.0", frameworkVersion: "3.32.0")

        XCTAssertEqual(framework.version, "2.5.0")
        XCTAssertEqual(framework.frameworkVersion, "3.32.0")
        XCTAssertEqual(framework.name, "flutter")
        XCTAssertFalse(framework.isNative)
    }

    func testReactNative_frameworkVersion_isKeptApartFromThePluginVersion() {
        let framework: SdkFramework = .reactNative(version: "0.4.0", frameworkVersion: "0.73.8")

        XCTAssertEqual(framework.version, "0.4.0")
        XCTAssertEqual(framework.frameworkVersion, "0.73.8")
        XCTAssertEqual(framework.name, "react-native")
        XCTAssertTrue(framework.isReactNative)
    }

    // The plugins built against the single-value cases keep compiling and report no
    // framework version — not their own version under the new name.
    func testExistingConstructorCalls_compileAndReportNoFrameworkVersion() {
        let flutter: SdkFramework = .flutter(version: "2.5.0")
        let reactNative: SdkFramework = .reactNative(version: "0.4.0")

        XCTAssertEqual(flutter.version, "2.5.0")
        XCTAssertNil(flutter.frameworkVersion)
        XCTAssertEqual(reactNative.version, "0.4.0")
        XCTAssertNil(reactNative.frameworkVersion)
        XCTAssertEqual(flutter, .flutter(version: "2.5.0", frameworkVersion: nil))
    }

    func testEmptyFrameworkVersion_isTreatedAsUnknown() {
        XCTAssertNil(SdkFramework.flutter(version: "2.5.0", frameworkVersion: "").frameworkVersion)
        XCTAssertNil(SdkFramework.reactNative(version: "0.4.0", frameworkVersion: "").frameworkVersion)
    }

    func testSwift_hasNoFrameworkVersion() {
        XCTAssertNil(SdkFramework.swift.frameworkVersion)
    }

    func testFrameworkVersion_takesPartInEquality() {
        XCTAssertNotEqual(SdkFramework.reactNative(version: "0.4.0", frameworkVersion: "0.73.8"),
                          SdkFramework.reactNative(version: "0.4.0", frameworkVersion: "0.74.0"))
        XCTAssertEqual(SdkFramework.reactNative(version: "0.4.0", frameworkVersion: "0.73.8"),
                       SdkFramework.reactNative(version: "0.4.0", frameworkVersion: "0.73.8"))
    }
}
