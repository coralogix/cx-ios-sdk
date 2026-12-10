//
//  SdkFramework.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 27/07/2025.
//

import Foundation

public enum SdkFramework: Equatable {
    case swift
    /// `version` is the plugin's own version; `frameworkVersion` is the Flutter or React Native
    /// runtime the app is built with, reported as `framework_version` when known.
    case flutter(version: String, frameworkVersion: String? = nil)
    case reactNative(version: String, frameworkVersion: String? = nil)
    
    var name: String {
        switch self {
        case .swift: return "swift"
        case .flutter: return "flutter"
        case .reactNative: return "react-native"
        }
    }
    
    var isNative: Bool {
        switch self {
        case .swift:
            return true
        case .flutter, .reactNative:
            return false
        }
    }
    
    var isReactNative: Bool {
        if case .reactNative = self { return true }
        return false
    }

    var version: String {
        switch self {
        case .flutter(let version, _), .reactNative(let version, _):
            return version
        case .swift:
            return Global.sdk.rawValue
        }
    }

    /// The hybrid framework's version, or nil for a native app and when the plugin did not
    /// supply a non-empty one, so the field is left out of the payload rather than sent blank.
    var frameworkVersion: String? {
        switch self {
        case .flutter(_, let frameworkVersion), .reactNative(_, let frameworkVersion):
            guard let frameworkVersion, !frameworkVersion.isEmpty else { return nil }
            return frameworkVersion
        case .swift:
            return nil
        }
    }
    
    var nativeVersion: String {
        return isNative ? Keys.undefined.rawValue : Global.sdk.rawValue
    }
}
