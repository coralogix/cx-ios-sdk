//
//  CoralogixExporterOptions.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 24/06/2025.
//

import Foundation
import CoralogixInternal
#if canImport(UIKit)
import UIKit
#endif

public struct CoralogixExporterOptions {
    
    public enum MobileVitalsType: String {
        case warmDetector
        case coldDetector
        case cpuDetector
        case memoryDetector
        case renderingDetector
        case slowFrozenFramesDetector
    }
    
    public enum InstrumentationType: String {
        case mobileVitals
        case custom
        case errors
        case network
        case userActions
        case anr
        case lifeCycle
    }

    /// Configuration for user context.
    var userContext: UserContext?
    
    /// Turns on/off internal debug logging
    let debug: Bool
    
    /// Applies for Fetch URLs. URLs that match that regex will not be traced.
    let ignoreUrls: [String]?
    
    /// A pattern for error messages which should not be sent to Coralogix. By default, all errors will be sent.
    let ignoreErrors: [String]?
    
    /// Coralogix account domain
    let coralogixDomain: CoralogixDomain
    
    /// Coralogix token
    var publicKey: String
    
    /// Environment
    let environment: String
    
    /// Application name
    var application: String
    
    /// Appliaction version
    var version: String
        
    var labels: [String: Any]?
    
    /// Number between 0-100 as a precentage of SDK should be init.
    var sdkSampler: SDKSampler

    /// Instrumentation categories that should keep emitting events regardless of the session
    /// sampling decision. Empty by default (all event types follow the session sample rate).
    var excludeFromSampling: Set<ExcludableInstrumentation>

    /// Holds a session that `sessionSampleRate` left out instead of dropping it, and sends it
    /// whole if an error happens in it. Off by default.
    let alwaysTrackSessionsWithErrors: Bool

    /// How sessions that are sent only with an error behave (see `SessionWithErrorConfig`).
    let onlyWithErrorConfig: SessionWithErrorConfig

    /// A list of instruments that you wish to switch off during runtime. all instrumentations are active by default.
    var instrumentations: [InstrumentationType: Bool]?
    
    /// Determines whether the SDK should collect the user's IP address and corresponding geolocation data. Defaults to true.
    var collectIPData: Bool
    
    /// Enable event access and modification before sending to Coralogix, supporting content modification, and event discarding.
    var beforeSend: (([String: Any]) -> [String: Any]?)?

    /// Called before `target_element_inner_text` is recorded for a tapped view.
    ///
    /// Return `true` to allow the text to be captured, `false` to redact it to `***`.
    /// Use this to redact sensitive labels (e.g. account numbers, personal data)
    /// on a per-view or per-text basis without disabling text capture globally.
    ///
    /// Redacted text is reported as `***` rather than omitted, so a redacted tap stays
    /// distinguishable from a tap on an element that had no text to begin with.
    ///
    /// - Important: This closure is called on the **main thread** only when the SDK would
    ///   otherwise record text — views where text extraction returns nothing (e.g. a plain
    ///   `UIView` with no label) never trigger this callback.
    ///   Keep the implementation fast and non-blocking.
    ///
    /// - Note: Views that are already masked never reach this closure, and their text is never
    ///   passed to it: a view inside a `cxMask` subtree, a `isSecureTextEntry` field, or a field
    ///   with a sensitive `textContentType` reports `***` outright.
    ///
    /// - Parameters:
    ///   - view: The UIView that was tapped.
    ///   - text: The text that the SDK is about to record.
    /// - Returns: `true` to include the text in the event, `false` to omit it.
    public let shouldSendText: ((UIView, String) -> Bool)?

    /// Called to resolve a human-readable name for a tapped view, used as `target_element`.
    ///
    /// Return a non-nil `String` to override the default UIKit class name for that view.
    /// Return `nil` to fall back to the resolved class name (e.g. `"UIButton"`).
    ///
    /// - Important: This closure is called on the **main thread** on every tap event.
    ///   Keep the implementation fast and non-blocking (no I/O, no locks, no heavy computation).
    ///
    /// - Parameter view: The UIView that was tapped.
    /// - Returns: A custom target name, or `nil` to use the class-name fallback.
    public let resolveTargetName: ((UIView) -> String?)?
    
    /// Alternative beforeSend for Other Platfoms.
    public var beforeSendCallBack: (([[String: Any]]) -> Void)?
    
    /// When set to `false`, disables Coralogix's automatic method swizzling.
    ///
    /// Swizzling is used to auto-instrument various system behaviors (e.g., view controller lifecycle,
    /// app delegate events, network calls). Disabling it gives you full manual control over instrumentation.
    ///
    /// - Remark: As of the current Coralogix SDK version, `enableSwizzling = false` only disables `NSURLSession` instrumentation.
    public var enableSwizzling: Bool
    
    public var proxyUrl: String?
    
    public var traceParentInHeader: [String: Any]?
    
    /// A list of mobile vitals that you wish to switch off during runtime. all mobile vitals are active by default.
    var mobileVitals: [MobileVitalsType: Bool]?

    /// Per-URL rules for capturing request/response headers and payloads.
    /// `nil` (default) disables all header and payload capture.
    public var networkExtraConfig: [NetworkCaptureRule]?

    /// Called before a `URLSession` request is instrumented. Return `false` to leave the request
    /// untouched: no network event and no `traceparent` header. `nil` (default) instruments every request.
    public let shouldInstrumentNetworkRequest: ((URLRequest) -> Bool)?
    
    /// Optional callback to receive OTLP-formatted trace data for external export.
    ///
    /// When set, this callback is invoked with `CoralogixTraceExporterData` containing spans
    /// converted to OTLP JSON format. This enables sending traces to OTLP-compatible backends
    /// (e.g., Jaeger, Zipkin, or other OpenTelemetry collectors) in addition to Coralogix.
    ///
    /// When this callback is configured, the SDK automatically strips `instrumentation_data`
    /// (raw OTel span fields) from the RUM payload sent to Coralogix to avoid duplicate data,
    /// mirroring the browser SDK behavior.
    ///
    /// - Important: The callback is invoked on a background thread (BatchSpanProcessor's
    ///   processing queue). Do not block the callback with long-running operations.
    ///   If you need to perform network I/O, dispatch to another queue.
    ///
    /// - Example:
    /// ```swift
    /// let options = CoralogixExporterOptions(
    ///     // ... other options ...
    ///     tracesExporter: { data in
    ///         // Send to your OTLP backend
    ///         if let jsonData = data.jsonData {
    ///             sendToOtlpBackend(jsonData)
    ///         }
    ///     }
    /// )
    /// ```
    public var tracesExporter: TracesExporterCallback?

    /// Extra rules for masking secrets in reported URLs. Sensitive parameters such as `token`,
    /// `code` and `password` are always masked; this can only add to them.
    public var urlMasking: UrlMaskingOptions

    public init(coralogixDomain: CoralogixDomain,
                userContext: UserContext? = nil,
                environment: String,
                application: String,
                version: String,
                publicKey: String,
                ignoreUrls: [String]? = nil,
                ignoreErrors: [String]? = nil,
                labels: [String: Any]? = nil,
                sessionSampleRate: Int = 100, // percent (0–100)
                excludeFromSampling: Set<ExcludableInstrumentation> = [],
                alwaysTrackSessionsWithErrors: Bool = false,
                onlyWithErrorConfig: SessionWithErrorConfig? = nil,
                instrumentations: [InstrumentationType: Bool]? = nil,
                collectIPData: Bool = true,
                beforeSend: (([String: Any]) -> [String: Any]?)? = nil,
                enableSwizzling: Bool = true,
                proxyUrl: String? = nil,
                traceParentInHeader: [String: Any]? = nil,
                mobileVitals: [MobileVitalsType: Bool]? = nil,
                networkExtraConfig: [NetworkCaptureRule]? = nil,
                shouldInstrumentNetworkRequest: ((URLRequest) -> Bool)? = nil,
                tracesExporter: TracesExporterCallback? = nil,
                shouldSendText: ((UIView, String) -> Bool)? = nil,
                resolveTargetName: ((UIView) -> String?)? = nil,
                urlMasking: UrlMaskingOptions = UrlMaskingOptions(),
                debug: Bool = false) {
        self.coralogixDomain = coralogixDomain
        self.userContext = userContext
        self.publicKey = publicKey
        self.ignoreUrls = ignoreUrls
        self.ignoreErrors = ignoreErrors
        self.debug = debug
        self.environment = environment
        self.application = application
        self.version = version
        self.labels = labels
        self.sdkSampler = SDKSampler(sampleRate: sessionSampleRate)
        self.excludeFromSampling = excludeFromSampling
        self.alwaysTrackSessionsWithErrors = alwaysTrackSessionsWithErrors
        self.onlyWithErrorConfig = onlyWithErrorConfig ?? SessionWithErrorConfig()
        self.instrumentations = instrumentations
        self.collectIPData = collectIPData
        self.beforeSend = beforeSend
        self.enableSwizzling = enableSwizzling
        self.proxyUrl = proxyUrl
        self.traceParentInHeader = traceParentInHeader
        self.mobileVitals = mobileVitals
        self.networkExtraConfig = networkExtraConfig
        self.shouldInstrumentNetworkRequest = shouldInstrumentNetworkRequest
        self.tracesExporter = tracesExporter
        self.shouldSendText = shouldSendText
        self.resolveTargetName = resolveTargetName
        self.urlMasking = urlMasking
    }
    
    internal func shouldInitInstrumentation(instrumentation: InstrumentationType) -> Bool {
        return self.instrumentations?[instrumentation] ?? true
    }

    /// Whether `instrumentation` should be installed at init, given the session's sampling roll.
    ///
    /// `enabled(i) = optOn(i) AND (sampledIn OR excludes(i))`. `instrumentations` is the source of
    /// truth: an instrumentation the caller switched off stays off in both branches, so
    /// `excludeFromSampling` can only ever relax the *sampling* condition — never re-enable
    /// something that was turned off. The exclude term is consequently unreachable while the
    /// session is sampled in.
    internal func shouldInstallInstrumentation(_ instrumentation: InstrumentationType,
                                              sampledIn: Bool) -> Bool {
        guard self.shouldInitInstrumentation(instrumentation: instrumentation) else { return false }
        return sampledIn || self.isExcludedFromSampling(instrumentation)
    }

    /// How a session with this sampling roll is reported. A sampled-in session is held until an
    /// error when `onlyWithErrorConfig.enable` is set; a sampled-out one is held instead of dropped
    /// when `alwaysTrackSessionsWithErrors` is set.
    internal func sessionMode(sampledIn: Bool) -> SessionMode {
        if sampledIn {
            return onlyWithErrorConfig.enable ? .errorOnly : .full
        }
        return alwaysTrackSessionsWithErrors ? .errorOnly : .dropped
    }

    /// Whether any session can be held until an error.
    internal var holdsSessionsForErrors: Bool {
        alwaysTrackSessionsWithErrors || onlyWithErrorConfig.enable
    }

    /// Whether `excludeFromSampling` requires `instrumentation` to keep running on a sampled-out session.
    internal func isExcludedFromSampling(_ instrumentation: InstrumentationType) -> Bool {
        self.excludeFromSampling.contains { $0.instrumentationTypes.contains(instrumentation) }
    }
    
    internal func shouldInitMobileVitals(mobileVital: MobileVitalsType) -> Bool {
        return self.mobileVitals?[mobileVital] ?? true
    }
    
    internal func getInitData() -> [String: Any] {
        var initData: [String: Any] = [:]
        initData[Keys.userContext.rawValue] = self.userContext?.getDictionary()
        initData[Keys.environment.rawValue] = self.environment
        initData[Keys.application.rawValue] = self.application
        initData[Keys.version.rawValue] = self.version
        initData[Keys.ignoreUrls.rawValue] = self.ignoreUrls
        initData[Keys.ignoreErrors.rawValue] = self.ignoreErrors
        initData[Keys.labels.rawValue] = self.labels
        initData[Keys.sessionSampleRate.rawValue] = self.sdkSampler.sampleRate
        initData[Keys.excludeFromSampling.rawValue] = self.excludeFromSampling.map(\.rawValue).sorted()
        initData[Keys.alwaysTrackSessionsWithErrors.rawValue] = self.alwaysTrackSessionsWithErrors
        initData[Keys.onlyWithErrorConfig.rawValue] = self.onlyWithErrorConfig.initData
        initData[Keys.instrumentations.rawValue] = self.getStatesAsDictionary(from: self.instrumentations)
        initData[Keys.collectIPData.rawValue] = self.collectIPData
        initData[Keys.enableSwizzling.rawValue] = self.enableSwizzling
        initData[Keys.proxyUrl.rawValue] = self.proxyUrl
        initData[Keys.traceParentInHeader.rawValue] = self.traceParentInHeader
        initData[Keys.mobileVitals.rawValue] = self.getStatesAsDictionary(from: self.mobileVitals)
        initData[Keys.debug.rawValue] = self.debug
        
        if self.beforeSend != nil {
            initData[Keys.beforeSend.rawValue] = Keys.exists.rawValue
        }
        return initData
    }
    
    private func getStatesAsDictionary<Key: RawRepresentable>(
        from items: [Key: Bool]?
    ) -> [String: Bool] where Key.RawValue == String {
        guard let items else { return [:] }

        return items.reduce(into: [String: Bool]()) { acc, pair in
            acc[pair.key.rawValue] = pair.value
        }
    }
}

extension ExcludableInstrumentation {
    /// Install-time instrumentations that must run when this category is listed in
    /// `excludeFromSampling`, so a sampled-out session can still produce the excluded events.
    ///
    /// A set rather than a single value because `.errors` covers two installers: the crash
    /// instrumentation and ANR monitoring. ANR reports are emitted as `.error` events, so excluding
    /// errors while leaving ANR uninstalled would let the export filter admit an event type nothing
    /// is left to produce.
    ///
    /// Empty for the three categories with no installer of their own — logs, custom spans and custom
    /// measurements all reach the tracer through public API calls gated on `isInitialized`, so there
    /// is nothing to install on their behalf.
    ///
    /// Empty for `.navigation` too, for the opposite reason: its instrumentation is never gated.
    /// `initializeNavigationInstrumentation` also advances the current view through
    /// `CoralogixExporter.set(cxView:)`, which is what gives every other span its `view` attribution,
    /// so it has to run whatever the sampling roll decided. Only whether the navigation *event* is
    /// exported follows the filter. Android maps this case to its own `InstrumentationKey.Navigation`
    /// because there the installer is gated; here there is nothing to switch back on.
    internal var instrumentationTypes: Set<CoralogixExporterOptions.InstrumentationType> {
        switch self {
        case .errors: return [.errors, .anr]
        case .network: return [.network]
        case .userInteractions: return [.userActions]
        case .mobileVitals: return [.mobileVitals]
        case .lifecycle: return [.lifeCycle]
        case .logs, .customSpan, .customMeasurement, .navigation: return []
        }
    }
}
