//
//  UserAgentManager.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 30/08/2025.
//
import Foundation
import CoralogixInternal
#if canImport(UIKit)
import UIKit
#endif

/// Builds the user agent once, synchronously, from system APIs, in the format shared with
/// the Android SDK: `<runtime>/<version> (<kernel>; <osName> <osVersion>; <model> Build/<buildId>)`.
public class UserAgentManager: NSObject {
    public static let shared = UserAgentManager()

    private let userAgent: String

    private override init() {
        self.userAgent = UserAgentManager.build()
        super.init()
    }

    public func getUserAgent() -> String {
        return userAgent
    }

    static func build(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        var system = utsname()
        uname(&system)
        let device = UIDevice.current
        let darwinRelease = cString(of: system.release)
        let model = modelIdentifier(machine: cString(of: system.machine), environment: environment)
        let buildId = buildIdentifier(hostBuild: sysctlString("kern.osversion"), environment: environment)

        let missing = [("release", darwinRelease), ("model", model), ("build", buildId)]
            .filter { $0.1.isEmpty }
            .map { $0.0 }
        if !missing.isEmpty {
            Log.w("[UserAgent] could not read \(missing.joined(separator: ", ")); left empty")
        }

        return format(darwinRelease: darwinRelease,
                      osName: device.systemName,
                      osVersion: device.systemVersion,
                      model: model,
                      build: buildId)
    }

    static func format(darwinRelease: String, osName: String, osVersion: String,
                       model: String, build: String) -> String {
        return "Darwin/\(darwinRelease) (Darwin; \(osName) \(osVersion); \(model) Build/\(build))"
    }

    /// On the simulator `machine` is the host architecture (`arm64`); the simulated device's
    /// identifier is only available from the environment.
    static func modelIdentifier(machine: String, environment: [String: String]) -> String {
        return environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
    }

    /// On the simulator `kern.osversion` is the host Mac's build; the simulated OS build is
    /// only available from the environment.
    static func buildIdentifier(hostBuild: String, environment: [String: String]) -> String {
        return environment["SIMULATOR_RUNTIME_BUILD_VERSION"] ?? hostBuild
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }

    private static func cString<T>(of field: T) -> String {
        return withUnsafeBytes(of: field) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
