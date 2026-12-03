//
//  Utils.swift
//
//
//  Created by Coralogix DEV TEAM on 14/01/2025.
//

#if canImport(UIKit)
import UIKit
#endif


public enum ImageFormat {
    case png
    case jpeg(compressionQuality: CGFloat)
}

public enum Global: String {
    case sdk = "2.26.5"
    case swiftVersion = "5.9"
    case coralogixPath = "/browser/v1beta/logs"
    case sessionReplayPath = "/browser/alpha/sessionrecording"

    public enum BatchSpan: Int {
        case maxExportBatchSize = 50
        case scheduleDelay = 2
        // Upper bound for a forced flush (CoralogixRum.flush) — long enough for one
        // synchronous upload attempt, short enough not to stall a dying process.
        case forceFlushTimeout = 5
    }
    
    static let monitoredPaths: Set<String> = [
        Global.coralogixPath.rawValue,
        Global.sessionReplayPath.rawValue
    ]

    /// CX-44687: per-process unique identifier, generated exactly once per process
    /// via Swift's `static let` initialization semantics. Used alongside `getpid()`
    /// as a defense-in-depth discriminator for in-process SDK re-init detection —
    /// iOS/macOS recycle PIDs across cold launches, so PID alone can yield a false
    /// "same process" match if the new process happens to receive the dead one's PID.
    /// A UUID generated in-memory at first access cannot collide.
    public static let processBootUUID: String = UUID().uuidString

    // Function to check if the URL contains any monitored path
    public static func containsMonitoredPath(_ urlString: String) -> Bool {
        return monitoredPaths.contains { path in
            urlString.contains(path)
        }
    }
    
    public static func appVersionInfo(indludeBuild: Bool = true) -> String {
        let dictionary = Bundle.main.infoDictionary!
        if let version = dictionary["CFBundleShortVersionString"] as? String,
           let build = dictionary["CFBundleVersion"] as? String {
            return indludeBuild ? version + " (" + build + ")" : version
        }
        return ""
    }
    
    public static func getOs() -> String {
        return UIDevice.current.systemName.lowercased()
    }
    
    public static func appName() -> String {
        return ProcessInfo.processInfo.processName
    }
    
    public static func getKeyWindow(connectedScenes: Set<UIScene> = UIApplication.shared.connectedScenes) -> UIWindow? {
        guard let windowScene = connectedScenes
                .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else {
            Log.e("No active window scene found")
            return nil
        }
        return windowScene.windows.first(where: { $0.isKeyWindow })
    }
    
    public static func cgImage(from data: Data) -> CGImage? {
        // Create a CGImageSource from the data
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
            Log.e("Failed to create image source.")
            return nil
        }
        
        // Create CGImage from the source
        let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
        return cgImage
    }
    
    /// The running OS version as `major.minor[.patch]`, e.g. `17.4` or `17.4.1` — the shape of
    /// `UIDevice.systemVersion`. Read from `ProcessInfo`, so it is safe off the main thread.
    public static func osVersionInfo() -> String {
        return formatOsVersion(ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func formatOsVersion(_ version: OperatingSystemVersion) -> String {
        let majorMinor = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion == 0 ? majorMinor : "\(majorMinor).\(version.patchVersion)"
    }

    /// Reduces an OS version recorded by an earlier SDK release in the human-readable form
    /// `Version 17.4.1 (Build 21E236)` to `17.4.1`. A value already in that shape is returned as is,
    /// and one with no version number in it is returned unchanged.
    public static func normalizedOsVersion(_ recorded: String) -> String {
        guard let range = recorded.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else {
            return recorded
        }
        return String(recorded[range])
    }
    
    public static func getDeviceModel() -> String {
        return UIDevice.current.model
    }
    
    /// The hardware model identifier, such as `iPhone17,1`. On the simulator `uname` reports the
    /// host architecture (`arm64`); the simulated device's identifier is only in the environment.
    public static func modelIdentifier(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let machine = withUnsafeBytes(of: sysinfo.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return modelIdentifier(machine: machine, environment: environment)
    }

    static func modelIdentifier(machine: String, environment: [String: String]) -> String {
        return environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
    }

    public static var identifier: String = modelIdentifier()
    
    public static func ciImageToData(_ ciImage: CIImage, format: ImageFormat = .png, context: CIContext = CIContext()) -> Data? {
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else {
            return nil
        }

        let uiImage = UIImage(cgImage: cgImage)
        switch format {
        case .png:
            return uiImage.pngData()
        case .jpeg(let compressionQuality):
            return uiImage.jpegData(compressionQuality: compressionQuality)
        }
    }
    
    public static func rounded(_ x: Double, places: Int) -> Double {
        let p = pow(10.0, Double(places))
        return (x * p).rounded() / p
    }
    
    public static func durationToMilliseconds(duration: [UInt64]) -> UInt64 {
        guard duration.count == 2 else { return 0 }

        let secondsInMs = duration[0] * 1000
        let nanosInMs = max(1, UInt64(round(Double(duration[1]) / 1_000_000.0)))

        return secondsInMs + nanosInMs
    }
    
    public static func updateLocation(tapData: inout [String: Any], touch: UITouch) {
        updateLocation(tapData: &tapData, location: touch.location(in: nil))
    }

    /// Overload for contexts where a live `UITouch` is unavailable (e.g. gesture recogniser callbacks).
    /// x/y are rounded to 2 decimal places for consistent RUM payloads.
    public static func updateLocation(tapData: inout [String: Any], location: CGPoint) {
        tapData[Keys.positionX.rawValue] = roundToTwoDecimals(location.x)
        tapData[Keys.positionY.rawValue] = roundToTwoDecimals(location.y)
    }

    /// Rounds a CGFloat/Double to 2 decimal places (e.g. 62.04064556 → 62.04).
    public static func roundToTwoDecimals(_ value: CGFloat) -> Double {
        (Double(value) * 100).rounded() / 100
    }
    
    public static func rects(from regions: [[String: Any]]) -> [CGRect] {
        var results: [CGRect] = []
        
        for region in regions {
            let x = (region["x"] as? CGFloat)
                ?? (region["x"] as? Double).map { CGFloat($0) }
                ?? (region["x"] as? Int).map { CGFloat($0) }
            
            let y = (region["y"] as? CGFloat)
                ?? (region["y"] as? Double).map { CGFloat($0) }
                ?? (region["y"] as? Int).map { CGFloat($0) }
            
            let width = (region["width"] as? CGFloat)
                ?? (region["width"] as? Double).map { CGFloat($0) }
                ?? (region["width"] as? Int).map { CGFloat($0) }
            
            let height = (region["height"] as? CGFloat)
                ?? (region["height"] as? Double).map { CGFloat($0) }
                ?? (region["height"] as? Int).map { CGFloat($0) }

            // Only append if valid
            if let x = x, let y = y, let width = width, let height = height {
                results.append(CGRect(x: x, y: y, width: width, height: height))
            }
        }
        
        return results
    }

    /// Whether the caller asked the SDK to leave `url` alone through `ignoreUrls`.
    ///
    /// Shared by the export filter and the `traceparent` injection gate: an ignored URL must get
    /// neither a network event nor a header, and two copies of this rule would eventually disagree
    /// about which of the two a given URL gets.
    public static func isURLIgnored(_ url: String, ignoreUrls: [String]?) -> Bool {
        guard let ignoreUrls, !ignoreUrls.isEmpty else { return false }
        if ignoreUrls.contains(url) { return true }
        return isURLMatchesRegexPattern(string: url, regexs: ignoreUrls)
    }

    public static func isURLMatchesRegexPattern(string: String, regexs: [String]) -> Bool {
        guard URL(string: string) != nil else {
            return false
        }

        for regex in regexs {
            do {
                let regex = try NSRegularExpression(pattern: regex)
                let range = NSRange(location: 0, length: string.utf16.count)
                if regex.firstMatch(in: string, options: [], range: range) != nil {
                    return true
                }
            } catch {
                Log.d("Invalid regex pattern: \(regex) — Error: \(error)")
                continue
            }
        }

        return false
    }
    
    public static func format(_ v: Double) -> String {
         String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), v)
    }
    
    public static func isEmulator() -> Bool {
#if targetEnvironment(simulator)
        // Code to execute on the Simulator
        return true
#else
        // Code to execute on a real device
        return false
#endif
    }
    // swiftlint:disable function_body_length
    // swiftlint:disable cyclomatic_complexity
    public static func getDeviceName() -> String {
        switch identifier {
#if os(iOS)
        case "iPod5,1": return "iPodTouch5"
        case "iPod7,1": return "iPodTouch6"
        case "iPod9,1": return "iPodTouch7"
        case "iPhone3,1", "iPhone3,2", "iPhone3,3": return "iPhone4"
        case "iPhone4,1": return "iPhone4s"
        case "iPhone5,1", "iPhone5,2": return "iPhone5"
        case "iPhone5,3", "iPhone5,4": return "iPhone5c"
        case "iPhone6,1", "iPhone6,2": return "iPhone5s"
        case "iPhone7,2": return "iPhone6"
        case "iPhone7,1": return "iPhone6Plus"
        case "iPhone8,1": return "iPhone6s"
        case "iPhone8,2": return "iPhone6sPlus"
        case "iPhone9,1", "iPhone9,3": return "iPhone7"
        case "iPhone9,2", "iPhone9,4": return "iPhone7Plus"
        case "iPhone8,4": return "iPhoneSE"
        case "iPhone10,1", "iPhone10,4": return "iPhone8"
        case "iPhone10,2", "iPhone10,5": return "iPhone8Plus"
        case "iPhone10,3", "iPhone10,6": return "iPhoneX"
        case "iPhone11,2": return "iPhoneXS"
        case "iPhone11,4", "iPhone11,6": return "iPhoneXSMax"
        case "iPhone11,8": return "iPhoneXR"
        case "iPhone12,1": return "iPhone11"
        case "iPhone12,3": return "iPhone11Pro"
        case "iPhone12,5": return "iPhone11ProMax"
        case "iPhone12,8": return "iPhoneSE2"
        case "iPhone13,2": return "iPhone12"
        case "iPhone13,1": return "iPhone12Mini"
        case "iPhone13,3": return "iPhone12Pro"
        case "iPhone13,4": return "iPhone12ProMax"
        case "iPhone14,5": return "iPhone13"
        case "iPhone14,4": return "iPhone13Mini"
        case "iPhone14,2": return "iPhone13Pro"
        case "iPhone14,3": return "iPhone13ProMax"
        case "iPhone14,6": return "iPhoneSE3"
        case "iPhone14,7": return "iPhone14"
        case "iPhone14,8": return "iPhone14Plus"
        case "iPhone15,2": return "iPhone14Pro"
        case "iPhone15,3": return "iPhone14ProMax"
        case "iPhone15,4": return "iPhone15"
        case "iPhone15,5": return "iPhone15Plus"
        case "iPhone16,1": return "iPhone15Pro"
        case "iPhone16,2": return "iPhone15ProMax"
        case "iPad2,1", "iPad2,2", "iPad2,3", "iPad2,4": return "iPad2"
        case "iPad3,1", "iPad3,2", "iPad3,3": return "iPad3"
        case "iPad3,4", "iPad3,5", "iPad3,6": return "iPad4"
        case "iPad4,1", "iPad4,2", "iPad4,3": return "iPadAir"
        case "iPad5,3", "iPad5,4": return "iPadAir2"
        case "iPad6,11", "iPad6,12": return "iPad5"
        case "iPad7,5", "iPad7,6": return "iPad6"
        case "iPad11,3", "iPad11,4": return "iPadAir3"
        case "iPad7,11", "iPad7,12": return "iPad7"
        case "iPad11,6", "iPad11,7": return "iPad8"
        case "iPad12,1", "iPad12,2": return "iPad9"
        case "iPad13,18", "iPad13,19": return "iPad10"
        case "iPad13,1", "iPad13,2": return "iPadAir4"
        case "iPad13,16", "iPad13,17": return "iPadAir5"
        case "iPad2,5", "iPad2,6", "iPad2,7": return "iPadMini"
        case "iPad4,4", "iPad4,5", "iPad4,6": return "iPadMini2"
        case "iPad4,7", "iPad4,8", "iPad4,9": return "iPadMini3"
        case "iPad5,1", "iPad5,2": return "iPadMini4"
        case "iPad11,1", "iPad11,2": return "iPadMini5"
        case "iPad14,1", "iPad14,2": return "iPadMini6"
        case "iPad6,3", "iPad6,4": return "iPadPro9Inch"
        case "iPad6,7", "iPad6,8": return "iPadPro12Inch"
        case "iPad7,1", "iPad7,2": return "iPadPro12Inch2"
        case "iPad7,3", "iPad7,4": return "iPadPro10Inch"
        case "iPad8,1", "iPad8,2", "iPad8,3", "iPad8,4": return "iPadPro11Inch"
        case "iPad8,5", "iPad8,6", "iPad8,7", "iPad8,8": return "iPadPro12Inch3"
        case "iPad8,9", "iPad8,10": return "iPadPro11Inch2"
        case "iPad8,11", "iPad8,12": return "iPadPro12Inch4"
        case "iPad13,4", "iPad13,5", "iPad13,6", "iPad13,7": return "iPadPro11Inch3"
        case "iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11": return "iPadPro12Inch5"
        case "iPad14,3", "iPad14,4": return "iPadPro11Inch4"
        case "iPad14,5", "iPad14,6": return "iPadPro12Inch6"
        case "AudioAccessory1,1": return "homePod"
        case "i386", "x86_64", "arm64": return ProcessInfo().environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "iOS"
#endif
        default: return identifier
        // swiftlint:enable function_body_length
        // swiftlint:enable cyclomatic_complexity
        }
    }
}

public enum CoralogixDomain: String {
    case EU1 = "https://ingress.eu1.rum-ingress-coralogix.com" // eu-west-1 (Ireland)
    case EU2 = "https://ingress.eu2.rum-ingress-coralogix.com" // eu-north-1 (Stockholm)
    case US1 = "https://ingress.us1.rum-ingress-coralogix.com" // us-east-2 (Ohio)
    case US2 = "https://ingress.us2.rum-ingress-coralogix.com" // us-west-2 (Oregon)
    case US3 = "https://ingress.us3.rum-ingress-coralogix.com"
    case AP1 = "https://ingress.ap1.rum-ingress-coralogix.com" // ap-south-1 (Mumbai)
    case AP2 = "https://ingress.ap2.rum-ingress-coralogix.com" // ap-southeast-1 (Singapore)
    case AP3 = "https://ingress.ap3.rum-ingress-coralogix.com" // ap-southeast-3 (Jakarta)
    case STG = "https://ingress.staging.rum-ingress-coralogix.com"

    func stringValue() -> String {
        switch self {
        case .EU1:
            return "EU1"
        case .EU2:
            return "EU2"
        case .US1:
            return "US1"
        case .US2:
            return "US2"
        case .US3:
            return "US3"
        case .AP1:
            return "AP1"
        case .AP2:
            return "AP2"
        case .AP3:
            return "AP3"
        case .STG:
            return "STG"
        }
    }
}
