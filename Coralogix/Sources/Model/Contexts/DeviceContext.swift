//
//  DeviceContext.swift
//  
//
//  Created by Coralogix DEV TEAM on 08/04/2024.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
import CoralogixInternal

struct DeviceContext {
    let networkConnectionType: String
    let networkConnectionSubtype: String
    let operatingSystem: String
    let osVersion: String
    let emulator: Bool
    let deviceName: String
    let deviceModel: String
    let userAgent: String
    
    init(otel: SpanDataProtocol) {
        self.networkConnectionType = otel.getAttribute(forKey: SemanticAttributes.networkConnectionType.rawValue) as? String ?? ""
        self.networkConnectionSubtype = otel.getAttribute(forKey: SemanticAttributes.networkConnectionSubtype.rawValue) as? String ?? ""
        self.deviceModel = Global.getDeviceModel()
        self.operatingSystem = Global.getOs()
        let runningOsVersion = Global.osVersionInfo()
        // A recovered crash reports the OS version it crashed under. A crash recorded by an earlier
        // SDK release stored the human-readable form; normalize it to the shape sent today.
        let crashedOsVersion = (otel.getAttribute(forKey: Keys.crashedOsVersion.rawValue) as? String)
            .map(Global.normalizedOsVersion)
        self.osVersion = crashedOsVersion ?? runningOsVersion
        self.emulator = Global.isEmulator()
        self.deviceName = Global.getDeviceName()
        // The user agent describes the running OS. A crash recorded before an OS update leaves it
        // empty rather than contradict `os_version`; the crashed OS's build was never stored.
        self.userAgent = osVersion == runningOsVersion ? UserAgentManager.shared.getUserAgent() : ""
    }
    
    func getDictionary() -> [String: Any] {
        var result = [String: Any]()
        if !self.networkConnectionType.isEmpty {
            result[Keys.networkConnectionType.rawValue] = self.networkConnectionType
        }
        
        if !self.networkConnectionSubtype.isEmpty {
            result[Keys.networkConnectionSubtype.rawValue] = self.networkConnectionSubtype
        }
        
        result[Keys.device.rawValue] = self.deviceModel
        result[Keys.deviceName.rawValue] = self.deviceName
        result[Keys.emulator.rawValue] = self.emulator
        result[Keys.operatingSystem.rawValue] = self.operatingSystem
        result[Keys.osVersion.rawValue] = self.osVersion
        result[Keys.userAgent.rawValue] = self.userAgent
        return result
    }
}
