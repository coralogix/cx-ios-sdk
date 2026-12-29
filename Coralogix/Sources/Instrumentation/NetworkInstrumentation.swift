//
//  NetworkInstrumentation.swift
//
//
//  Created by Coralogix DEV TEAM on 07/04/2024.
//

import Foundation
import CoralogixInternal

extension CoralogixRum {
    private static let exporterQueue = DispatchQueue(label: Keys.queueExporter.rawValue)
    
    /// Current options for network instrumentation callbacks. Updated on each SDK initialization
    /// so swizzled closures (which persist across reinitializations) can access the latest config.
    /// Protected by `exporterQueue` for thread-safe access.
    private static var currentNetworkOptions: CoralogixExporterOptions?
    
    /// Weak reference to the current CoralogixRum instance for instrumentation callbacks (CX-37986).
    /// Updated on each SDK initialization so swizzled closures can access session metadata.
    private static weak var currentInstance: CoralogixRum?
    
    /// The one URLSession instrumentation in the process. Swizzling is global and installed once, bound
    /// to the instance that installed it, so a later init reconfigures this instance instead of
    /// creating another. A lock of its own, not `exporterQueue`: creating the instance swizzles and
    /// starts a probe task, whose swizzled path reads `getCurrentNetworkOptions()` on this thread.
    private static var urlSessionInstrumentation: URLSessionInstrumentation?
    private static let urlSessionInstrumentationLock = NSLock()

    /// Creates the process's URLSession instrumentation on first use; afterwards sets `configuration`
    /// on that same instance and returns it.
    internal static func installURLSessionInstrumentation(
        configuration: URLSessionInstrumentationConfiguration
    ) -> URLSessionInstrumentation {
        urlSessionInstrumentationLock.lock()
        defer { urlSessionInstrumentationLock.unlock() }
        if let installed = urlSessionInstrumentation {
            installed.configuration = configuration
            return installed
        }
        let created = URLSessionInstrumentation(configuration: configuration)
        urlSessionInstrumentation = created
        return created
    }

    /// Returns the current network options for use in instrumentation callbacks.
    /// Thread-safe access via `exporterQueue`.
    internal static func getCurrentNetworkOptions() -> CoralogixExporterOptions? {
        var opts: CoralogixExporterOptions?
        exporterQueue.sync { opts = currentNetworkOptions }
        return opts
    }
    
    /// Returns the current CoralogixRum instance for instrumentation callbacks.
    internal static func getCurrentInstance() -> CoralogixRum? {
        var instance: CoralogixRum?
        exporterQueue.sync { instance = currentInstance }
        return instance
    }

    public func initializeNetworkInstrumentation() {
        guard let options = self.options else {
            Log.e("[Coralogix] missing coralogix options")
            return
        }
        
        if options.enableSwizzling == true {
            self.readinessGroup.enter()
            
            if Thread.isMainThread {
                // Run immediately, avoid async race
                let group = readinessGroup
                defer { group.leave() }
                self.initializeInstrumentation(options: options)
                self.isNetworkInstrumentationReady = true
            } else {
                // Schedule on main, wait until done
                let group = readinessGroup
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.initializeInstrumentation(options: options)
                    self.isNetworkInstrumentationReady = true
                    group.leave()
                }
                
                // 🚦 Block background thread briefly to ensure swizzling is ready
                let start = Date()
                let result = readinessGroup.wait(timeout: .now() + 0.5)
                let elapsed = Date().timeIntervalSince(start)
                
                if result == .timedOut {
                    Log.w("[Coralogix] initializeNetworkInstrumentation() timed out after \(elapsed)s. Swizzling may be incomplete!")
                } else if elapsed > 0 {
                    Log.d("[Coralogix] initializeNetworkInstrumentation() waited \(elapsed)s for network swizzling.")
                }
            }
        } else {
            Log.e("[Coralogix] Swizzling is disabled")
        }
    }
    
    internal func initializeInstrumentation(options: CoralogixExporterOptions) {
        // Store options and instance statically so swizzled closures can access the latest config (CX-37986).
        // Swizzling only happens once but closures persist; static storage ensures they see current state.
        Self.exporterQueue.sync {
            Self.currentNetworkOptions = options
            Self.currentInstance = self
        }
        
        let tracer = ownTracerProvider.get(instrumentationName: Self.urlSessionInstrumentationName,
                                   instrumentationVersion: Self.urlSessionInstrumentationVersion)
        let configuration = URLSessionInstrumentationConfiguration(
            shouldInstrument: { request in
                Self.shouldInstrument(request, options: Self.getCurrentNetworkOptions())
            },
            spanCustomization: Self.spanCustomizationStatic,
            shouldInjectTracingHeaders: { request in
                // Use static options to support SDK reinitialization with different tracing config (CX-37986)
                guard let currentOptions = Self.getCurrentNetworkOptions() else { return false }
                return Self.shouldAddTraceParentStatic(to: request, options: currentOptions)
            },
            shouldCollectResponsePayload: { request in
                // Use static options to support SDK reinitialization with different networkExtraConfig (CX-37986)
                guard let currentOptions = Self.getCurrentNetworkOptions() else { return false }
                return Self.shouldCollectResponsePayload(for: request, options: currentOptions)
            },
            shouldCollectRequestPayload: { request in
                // Use static options to support SDK reinitialization with different networkExtraConfig (CX-37986)
                guard let currentOptions = Self.getCurrentNetworkOptions() else { return false }
                return Self.shouldCollectRequestPayload(for: request, options: currentOptions)
            },
            receivedResponse: Self.handleReceivedResponse(response:data:span:request:),
            delegateClassesToInstrument: Self.urlSessionDelegateClassesForReactNative(),
            tracer: tracer
        )
        self.sessionInstrumentation = Self.installURLSessionInstrumentation(configuration: configuration)
    }
    
    /// The instrumentation scope network spans have always been exported under.
    static let urlSessionInstrumentationName = "NSURLSession"
    static let urlSessionInstrumentationVersion = "0.0.1"

    /// React Native uses `RCTHTTPRequestHandler` as its `NSURLSessionDataDelegate` and does not use the
    /// completion-handler API, so response body is only available if this delegate class is instrumented.
    /// Returns the class in an array when present at runtime, and an empty array otherwise.
    /// Never returns nil: upstream OpenTelemetry treats a nil list as "scan every loaded class and
    /// swizzle each session delegate it finds", which would reach into the host app's own classes.
    /// - Note: Class name is fixed; if React Native renames this class in a future version, this integration will no-op until updated.
    static func urlSessionDelegateClassesForReactNative(
        className: String = reactNativeHTTPRequestHandlerClassName
    ) -> [AnyClass] {
        guard let cls = NSClassFromString(className) else { return [] }
        return [cls]
    }

    static let reactNativeHTTPRequestHandlerClassName = "RCTHTTPRequestHandler"

    /// Returns whether response body should be buffered for this request (rule-based; used for collectResPayload).
    private static func shouldCollectResponsePayload(for request: URLRequest, options: CoralogixExporterOptions) -> Bool {
        guard let configs = options.networkExtraConfig, !configs.isEmpty else { return false }
        let urlString = request.url?.absoluteString ?? ""
        return resolveConfigForUrl(urlString, configs: configs)?.collectResPayload ?? false
    }

    /// Returns whether request body should be captured for this request (rule-based; used for collectReqPayload).
    private static func shouldCollectRequestPayload(for request: URLRequest, options: CoralogixExporterOptions) -> Bool {
        guard let configs = options.networkExtraConfig, !configs.isEmpty else { return false }
        let urlString = request.url?.absoluteString ?? ""
        return resolveConfigForUrl(urlString, configs: configs)?.collectReqPayload ?? false
    }

    internal func shouldAddTraceParent(to request: URLRequest, options: CoralogixExporterOptions) -> Bool {
        Self.shouldAddTraceParentStatic(to: request, options: options)
    }
    
    /// Static version for use in swizzled closures that persist across SDK reinitializations (CX-37986).
    private static func shouldAddTraceParentStatic(to request: URLRequest, options: CoralogixExporterOptions) -> Bool {
        guard let requestURLString = request.url?.absoluteString else {
            return false
        }
        
        if requestURLString.contains(options.coralogixDomain.rawValue) {
            return false
        }

        guard let traceParentDict = options.traceParentInHeader else {
            return false
        }
        
        let traceParent = TraceParentInHeader(params: traceParentDict)
        
        guard traceParent.enable else {
            return false
        }

        // A URL the caller put in `ignoreUrls` is left alone entirely — no event and no header.
        // Injecting here would trace a request the option promises is not traced, and would put a
        // `traceparent` the backend can never correlate on the wire, since the export filter drops
        // the matching span. Android makes the same decision in its interceptor.
        //
        // Kept below the guards above, never beside the `coralogixDomain` check: matching compiles an
        // `NSRegularExpression` per pattern, and an app with tracing off must not pay for it.
        if Global.isURLIgnored(requestURLString, ignoreUrls: options.ignoreUrls) {
            return false
        }

        if let allowedUrls = traceParent.allowedTracingUrls, !allowedUrls.isEmpty {
            if allowedUrls.contains(requestURLString) {
                return true
            }
            
            return Global.isURLMatchesRegexPattern(string: requestURLString, regexs: allowedUrls)
        }
        
        return true
    }
    
    internal static func shouldInstrument(_ request: URLRequest, options: CoralogixExporterOptions?) -> Bool {
        options?.shouldInstrumentNetworkRequest?(request) ?? true
    }

    private func spanCustomization(request: URLRequest, spanBuilder: SpanBuilder) {
        Self.spanCustomizationStatic(request: request, spanBuilder: spanBuilder)
    }
    
    /// Static version for use in swizzled closures that persist across SDK reinitializations (CX-37986).
    internal static func spanCustomizationStatic(request: URLRequest, spanBuilder: SpanBuilder) {
        spanBuilder.setAttribute(key: Keys.eventType.rawValue, value: CoralogixEventType.networkRequest.rawValue)
        spanBuilder.setAttribute(key: Keys.source.rawValue, value: EventSource.fetch.rawValue)

        // Freeze the user at request-start: the live one, since setUserContext does not update
        // currentNetworkOptions, and the one that sent the request, even if it changes before the response.
        // Without a live instance, keep the user from initialization. A cleared user stays cleared.
        // Environment is set here too, not when the response arrives: a request that fails without a
        // response (timeout, offline, DNS) never reaches the response handler.
        let options: CoralogixExporterOptions?
        if let instance = getCurrentInstance() {
            options = instance.options
        } else {
            options = getCurrentNetworkOptions()
        }
        let userContext = options?.userContext
        spanBuilder.setAttribute(key: Keys.environment.rawValue, value: options?.environment ?? "")
        spanBuilder.setAttribute(key: Keys.userId.rawValue, value: userContext?.userId ?? "")
        spanBuilder.setAttribute(key: Keys.userName.rawValue, value: userContext?.userName ?? "")
        spanBuilder.setAttribute(key: Keys.userEmail.rawValue, value: userContext?.userEmail ?? "")

        // Network spans must share the same session as the rest of the SDK's events
        // (CX-37986). `sessionSpanAttributes()` routes through `getSessionMetadata()`
        // so the 1-hour rotation check fires at span-emission time and the prev-session
        // breadcrumbs land here too, matching CoralogixRum.addSessionAndPrevSessionMetadata.
        guard let instance = getCurrentInstance(), let sessionManager = instance.sessionManager else {
            Log.w("[Coralogix] ⚠️ Network span missing session attributes — CoralogixRum instance or sessionManager is nil. Span will still be exported without session_id.")
            return
        }
        for attr in sessionManager.sessionSpanAttributes() {
            spanBuilder.setAttribute(key: attr.key, value: attr.value)
        }

        // Freeze the view at request-start (the screen that launched it). See addViewMetadata.
        if let viewManager = instance.coralogixExporter?.getViewManager() {
            spanBuilder.setAttribute(key: Keys.spanViewName.rawValue, value: viewManager.currentViewName ?? Keys.undefined.rawValue)
            if let viewNumber = viewManager.getViewNumber() {
                spanBuilder.setAttribute(key: Keys.spanViewNumber.rawValue, value: AttributeValue.int(viewNumber))
            }
        }

        // The app's state at request-start, with the view. See addAppStateMetadata.
        if let isForeground = instance.coralogixExporter?.getAppStateManager().isForeground {
            spanBuilder.setAttribute(key: Keys.spanIsForeground.rawValue, value: isForeground)
        }
    }
    
    /// Static handler so `URLSessionInstrumentationConfiguration` does not strongly retain a `CoralogixRum` instance across SDK reinitializations (CX-37986).
    private static func handleReceivedResponse(response: URLResponse, data: DataOrFile?, span: any Span, request: URLRequest?) {
        if let httpResponse = response as? HTTPURLResponse {
            let logSeverity = severity(forHttpStatusCode: httpResponse.statusCode)
            span.setAttribute(key: Keys.severity.rawValue, value: AttributeValue.int(logSeverity.rawValue))
        }
        
        // Use static options to support SDK reinitialization with different config (CX-37986).
        guard let options = Self.getCurrentNetworkOptions() else {
            Log.w("[Coralogix] CoralogixExporterOptions unexpectedly nil during network response handling — skipping span enrichment")
            return
        }

        // Network capture: allowlisted request/response headers when a rule matches (CX-33233)
        guard let configs = options.networkExtraConfig, !configs.isEmpty else { return }
        let requestUrl = request?.url?.absoluteString ?? (response as? HTTPURLResponse)?.url?.absoluteString ?? ""
        // Empty or invalid requestUrl → resolveConfigForUrl returns nil; no header capture.
        guard let rule = resolveConfigForUrl(requestUrl, configs: configs) else { return }

        // Request headers (allowlisted by rule.reqHeaders)
        if let reqHeaders = rule.reqHeaders, let req = request, let allReq = req.allHTTPHeaderFields, !allReq.isEmpty {
            let filtered = NetworkCaptureRule.filterHeaders(allReq, allowlist: reqHeaders)
            if !filtered.isEmpty {
                let dictAny = Dictionary(uniqueKeysWithValues: filtered.map { ($0.key, $0.value as Any) })
                let json = Helper.convertDictionaryToJsonString(dict: dictAny)
                span.setAttribute(key: Keys.requestHeaders.rawValue, value: AttributeValue.string(json))
            }
        }
        // Response headers (allowlisted by rule.resHeaders)
        if let resHeaders = rule.resHeaders, let httpResponse = response as? HTTPURLResponse {
            let allRes = NetworkCaptureRule.responseHeadersDictionary(from: httpResponse)
            let filtered = NetworkCaptureRule.filterHeaders(allRes, allowlist: resHeaders)
            if !filtered.isEmpty {
                let dictAny = Dictionary(uniqueKeysWithValues: filtered.map { ($0.key, $0.value as Any) })
                let json = Helper.convertDictionaryToJsonString(dict: dictAny)
                span.setAttribute(key: Keys.responseHeaders.rawValue, value: AttributeValue.string(json))
            }
        }
        // Response body (CX-33234): stringify by content-type, 1024-char limit (drop if over, no truncation)
        // dataOrFile can be Data or Optional(Data) depending on completion-handler signature, so we unwrap.
        if rule.collectResPayload, let responseData = NetworkCaptureRule.responseData(from: data), let httpResponse = response as? HTTPURLResponse {
            let headers = NetworkCaptureRule.responseHeadersDictionary(from: httpResponse)
            let contentType = headers.first { $0.key.lowercased() == "content-type" }?.value
            if let payload = NetworkCaptureRule.stringifyBody(data: responseData, contentType: contentType) {
                span.setAttribute(key: Keys.responsePayload.rawValue, value: AttributeValue.string(payload))
                Log.d("[Coralogix] response_payload set on span (\(payload.count) chars). See network_request_context.response_payload in RUM.")
            } else {
                Log.d("[Coralogix] response_payload skipped: stringifyBody returned nil (contentType: \(contentType ?? "nil"), dataLen: \(responseData.count))")
            }
        } else if rule.collectResPayload {
            Log.d("[Coralogix] response_payload skipped: no Data (type: \(type(of: data))) or response not HTTPURLResponse")
        }
    }
    
    // MARK: - Hybrid Network API

    /// Resolves the (traceId, spanId) the exported RUM span should carry for a hybrid network request.
    ///
    /// Hybrid layers (Flutter `CxDioInterceptor`, React Native) inject the `traceparent` on the wire
    /// themselves and report the ids they used. A request made while a global custom span is active
    /// reports them under `customTraceId`/`customSpanId`; every other request reports the per-request
    /// wire ids under `traceId`/`spanId`. Prefer the custom-span pair, then fall back to the per-request
    /// pair, so the exported span's trace id matches the `traceparent` actually sent to the backend and
    /// the mobile request stitches to its backend trace. Resolved as a pair to avoid mixing a trace id
    /// from one source with a span id from another. Android resolves the same way; iOS previously read
    /// only `customTraceId`/`customSpanId`, dropping the wire ids for ordinary requests.
    internal static func resolveHybridTraceContext(from dictionary: [String: Any]) -> (traceId: String, spanId: String) {
        func nonEmpty(_ key: Keys) -> String? {
            guard let value = dictionary[key.rawValue] as? String, !value.isEmpty else { return nil }
            return value
        }
        if let traceId = nonEmpty(.customTraceId), let spanId = nonEmpty(.customSpanId) {
            return (traceId, spanId)
        }
        if let traceId = nonEmpty(.traceId), let spanId = nonEmpty(.spanId) {
            return (traceId, spanId)
        }
        return ("", "")
    }

    /// Implementation called by `CoralogixRum.setNetworkRequestContext(dictionary:)`.
    internal func reportHybridNetworkRequest(_ dictionary: [String: Any]) {
        guard validateHybridNetworkRequest(dictionary) else { return }

        // The wrapper sent `00` for this request, so no event may exist for it, whatever the session
        // says now: that covers a session that rotated in mid-request, a request started before
        // initialization finished, and network being excluded.
        if Self.coerceToBool(dictionary[Keys.traceparentSampled.rawValue]) == false { return }

        // The wrapper echoes the session its `networkRequestSampling()` answer was for, so the request is
        // reported in the session it started in, as a native request is — this span is made at completion.
        // Resolved before the span exists, and stamped explicitly below, so a rotation in between cannot
        // move it: one whose session is gone is dropped rather than reported in a session it never belonged to.
        var startSession: [(key: String, value: AttributeValue?)]?
        if let startSessionId = dictionary[Keys.traceparentSessionId.rawValue] as? String, !startSessionId.isEmpty {
            guard let attributes = self.coralogixExporter?.getSessionManager().startSessionSpanAttributes(startSessionId) else {
                return
            }
            startSession = attributes
        }

        // Back-date the span start: the emitted duration is derived from span timing,
        // so this is how the hybrid layer's own measurement becomes the reported duration.
        let durationMs = Self.coerceToDurationMs(dictionary[Keys.duration.rawValue])
        let span = getSpan(startTime: durationMs.map { Date(timeIntervalSinceNow: -$0 / 1000.0) })

        // The app's state when the request started, echoed like the session: `getSpan` stamped the one at
        // completion. Without an echo the state at the start is not known, so the flag is left out.
        span.setAttribute(key: Keys.spanIsForeground.rawValue,
                          value: Self.coerceToBool(dictionary[Keys.isForeground.rawValue]).map(AttributeValue.bool))

        let statusCodeInt = coerceToInt(dictionary[Keys.statusCode.rawValue])
        if let status = statusCodeInt {
            let logSeverity = Self.severity(forHttpStatusCode: status)
            span.setAttribute(key: Keys.severity.rawValue, value: AttributeValue.int(logSeverity.rawValue))
        }

        span.setAttribute(key: SemanticAttributes.httpUrl.rawValue, value: dictionary[Keys.url.rawValue] as? String ?? "")
        span.setAttribute(key: SemanticAttributes.netPeerName.rawValue, value: dictionary[Keys.host.rawValue] as? String ?? "")
        span.setAttribute(key: SemanticAttributes.httpMethod.rawValue, value: dictionary[Keys.method.rawValue] as? String ?? "")
        if let status = statusCodeInt {
            span.setAttribute(key: SemanticAttributes.httpStatusCode.rawValue, value: status)
        }
        // The OTel span status text is unavailable on iOS export (getStatusText is stubbed),
        // so the bridge-reported reason phrase travels as a span attribute instead.
        // Note: the bridge dictionary may also carry `error_message` (older hybrid plugin
        // versions send it); it is deliberately NOT exported — the browser SDK's wire schema
        // has no error_message in network_request_context, and neither does Android.
        if let statusText = dictionary[Keys.statusText.rawValue] as? String, !statusText.isEmpty {
            span.setAttribute(key: Keys.statusText.rawValue, value: AttributeValue.string(statusText))
        }
        span.setAttribute(key: SemanticAttributes.httpResponseBodySize.rawValue, value: dictionary[Keys.httpResponseBodySize.rawValue] as? Int ?? 0)
        span.setAttribute(key: SemanticAttributes.httpTarget.rawValue, value: dictionary[Keys.fragments.rawValue] as? String ?? "")
        span.setAttribute(key: SemanticAttributes.httpScheme.rawValue, value: dictionary[Keys.schema.rawValue] as? String ?? "")
        let traceContext = Self.resolveHybridTraceContext(from: dictionary)
        span.setAttribute(key: Keys.customSpanId.rawValue, value: traceContext.spanId)
        span.setAttribute(key: Keys.customTraceId.rawValue, value: traceContext.traceId)

        let requestUrl = dictionary[Keys.url.rawValue] as? String ?? ""
        var options: CoralogixExporterOptions?
        CoralogixRum.exporterQueue.sync { options = self.options }

        for attribute in startSession ?? [] {
            span.setAttribute(key: attribute.key, value: attribute.value)
        }
        let configs = options?.networkExtraConfig
        let rule = configs.flatMap { resolveConfigForUrl(requestUrl, configs: $0) }

        // Request headers: merge JS-visible headers with natively-stored headers (which include
        // traceparent injected by URLSession instrumentation — invisible to the JS interceptor).
        // Native headers win on conflicts (e.g. traceparent); then filter by reqHeaders allowlist.
        let nativeReqHeaders = sessionInstrumentation?.nativeRequestHeaders(forUrl: requestUrl)
        var mergedReqHeaders = (dictionary[Keys.requestHeaders.rawValue] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
        if let native = nativeReqHeaders {
            mergedReqHeaders.merge(native) { _, nativeValue in nativeValue }
        }
        if !mergedReqHeaders.isEmpty {
            let filtered: [String: String]
            if let allowlist = rule?.reqHeaders {
                filtered = NetworkCaptureRule.filterHeaders(mergedReqHeaders, allowlist: allowlist)
            } else {
                filtered = mergedReqHeaders
            }
            if !filtered.isEmpty {
                let dictAny = Dictionary(uniqueKeysWithValues: filtered.map { ($0.key, $0.value as Any) })
                let json = Helper.convertDictionaryToJsonString(dict: dictAny)
                span.setAttribute(key: Keys.requestHeaders.rawValue, value: AttributeValue.string(json))
            }
        } else if let reqHeaders = dictionary[Keys.requestHeaders.rawValue] as? String, !reqHeaders.isEmpty {
            span.setAttribute(key: Keys.requestHeaders.rawValue, value: AttributeValue.string(reqHeaders))
        }

        // Response headers: filter by the rule's resHeaders allowlist when a rule is configured.
        if let resHeadersDict = dictionary[Keys.responseHeaders.rawValue] as? [String: Any] {
            let allRes = resHeadersDict.compactMapValues { $0 as? String }
            let filtered: [String: String]
            if let allowlist = rule?.resHeaders {
                filtered = NetworkCaptureRule.filterHeaders(allRes, allowlist: allowlist)
            } else {
                filtered = allRes
            }
            if !filtered.isEmpty {
                let dictAny = Dictionary(uniqueKeysWithValues: filtered.map { ($0.key, $0.value as Any) })
                let json = Helper.convertDictionaryToJsonString(dict: dictAny)
                span.setAttribute(key: Keys.responseHeaders.rawValue, value: AttributeValue.string(json))
            }
        } else if let resHeaders = dictionary[Keys.responseHeaders.rawValue] as? String, !resHeaders.isEmpty {
            span.setAttribute(key: Keys.responseHeaders.rawValue, value: AttributeValue.string(resHeaders))
        }
        if let reqPayload = dictionary[Keys.requestPayload.rawValue] as? String, !reqPayload.isEmpty {
            span.setAttribute(key: Keys.requestPayload.rawValue, value: AttributeValue.string(reqPayload))
        }
        if let resPayload = dictionary[Keys.responsePayload.rawValue] as? String, !resPayload.isEmpty {
            span.setAttribute(key: Keys.responsePayload.rawValue, value: AttributeValue.string(resPayload))
        }

        span.end()
    }

    /// Validates the hybrid network request dictionary. Returns false when required fields are missing or invalid (event is dropped and a warning is logged).
    private func validateHybridNetworkRequest(_ dictionary: [String: Any]) -> Bool {
        guard let url = dictionary[Keys.url.rawValue] as? String,
              !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Log.w("setNetworkRequestContext: missing or invalid required key '\(Keys.url.rawValue)' — event dropped")
            return false
        }
        return true
    }

    private func getSpan(startTime: Date? = nil) -> any Span {
        return makeSpan(event: .networkRequest, source: .fetch, severity: .info, startTime: startTime)
    }

    /// Longest hybrid-reported request duration accepted, in milliseconds (24 hours).
    /// Larger values are bridge bugs, and back-dating a span start that far would overflow the
    /// UInt64 nanosecond conversion in the export pipeline — so they are treated as absent.
    internal static let maxHybridDurationMs: Double = 86_400_000

    /// Normalizes a hybrid boolean. Platform channels deliver `Bool` (bridged through `NSNumber`) and
    /// some bridges stringify, so `"true"`/`"false"` are accepted too; anything else reads as absent.
    private static func coerceToBool(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let string = value as? String { return Bool(string) }
        return nil
    }

    /// Normalizes a hybrid payload value to a raw Double. Platform channels deliver numbers as
    /// Int, Int64, Double, or NSNumber depending on the bridge and value size; some bridges
    /// stringify — all are accepted. Domain validation belongs to the caller.
    private static func coerceToRawDouble(_ value: Any?) -> Double? {
        // Bool bridges to NSNumber on Darwin, so it must be rejected before the NSNumber cast.
        guard let value, !(value is Bool) else { return nil }
        if let number = value as? NSNumber {
            return number.doubleValue
        }
        if let string = value as? String {
            return Double(string)
        }
        return nil
    }

    /// Coerces the hybrid payload `duration` value to milliseconds. Returns nil for negative,
    /// non-finite, non-numeric, missing, or absurdly large (> `maxHybridDurationMs`) values;
    /// callers treat nil as "no duration reported".
    internal static func coerceToDurationMs(_ value: Any?) -> Double? {
        guard let raw = coerceToRawDouble(value), raw.isFinite else { return nil }
        return (0...maxHybridDurationMs).contains(raw) ? raw : nil
    }

    /// Severity of a network event: 4xx and 5xx responses are errors, everything else is info.
    /// Shared by the native and hybrid paths so both classify a status code the same way.
    internal static func severity(forHttpStatusCode statusCode: Int) -> CoralogixLogSeverity {
        return statusCode >= 400 ? .error : .info
    }

    /// Coerces hybrid payload value (Int, Double, NSNumber, String) to Int for status_code.
    /// Returns nil for non-numeric or out-of-range (outside 100...599) values.
    internal func coerceToInt(_ value: Any?) -> Int? {
        guard let raw = Self.coerceToRawDouble(value), let intValue = Int(exactly: raw) else {
            return nil
        }
        return (100...599).contains(intValue) ? intValue : nil
    }
}
