/*
 * Copyright The OpenTelemetry Authors
 * SPDX-License-Identifier: Apache-2.0
 */

import Foundation
import CoralogixInternal

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct NetworkRequestState {
    var request: URLRequest?
    var dataProcessed: Data?
    
    mutating func setRequest(_ request: URLRequest) {
        self.request = request
    }
    
    mutating func setData(_ data: Data) {
        dataProcessed = data
    }
}

private var idKey: Void?

public class URLSessionInstrumentation {
    private var requestMap = [String: NetworkRequestState]()
    /// Response body chunks keyed by task ID. Only populated when shouldCollectResponsePayload(request) is true (CX-33234).
    /// Accumulated size is capped at `maxResponseBodyStoreBytes` to avoid unbounded memory (wrong expectedContentLength or streaming).
    private var responseBodyStore = [String: Data]()
    /// Max bytes to buffer per task for response body capture; aligned with downstream 1024-char limit (avoid unbounded growth).
    private static let maxResponseBodyStoreBytes = 64 * 1024

    /// Request headers keyed by absolute URL, populated when an instrumented request is stored.
    /// Used by the React Native hybrid path to retrieve natively-injected headers (e.g. traceparent)
    /// which are invisible to the JS interceptor. Capped at maxNativeHeadersEntries to bound memory.
    private var nativeRequestHeadersByUrl = [String: [String: String]]()
    /// Tracks insertion order for FIFO eviction — oldest key is at index 0.
    private var nativeRequestHeadersKeyOrder = [String]()
    private static let maxNativeHeadersEntries = 100
    
    private var _configuration: URLSessionInstrumentationConfiguration
    public var configuration: URLSessionInstrumentationConfiguration {
        get { configurationQueue.sync { _configuration } }
    }
    
    /// Shared instance used by swizzled methods. Updated on each SDK initialization so
    /// configuration callbacks (e.g. `shouldCollectResponsePayload`) reflect the latest options.
    /// This avoids swizzled closures referencing stale instrumentation instances when the SDK
    /// is reinitialized (e.g. during unit tests with different `networkExtraConfig`).
    private static var sharedInstance: URLSessionInstrumentation?
    private static let sharedInstanceLock = NSLock()
    
    /// Returns the current shared instance for use in swizzled callbacks.
    internal static var shared: URLSessionInstrumentation? {
        sharedInstanceLock.lock()
        defer { sharedInstanceLock.unlock() }
        return sharedInstance
    }
    
    private let queue = DispatchQueue(label: "io.opentelemetry.ddnetworkinstrumentation", attributes: .concurrent)
    /// Serial queue for response body interception store (CX-33234).
    private let captureQueue = DispatchQueue(label: "com.coralogix.network-capture")
    private let configurationQueue = DispatchQueue(label: "io.opentelemetry.configuration")
    
    static var instrumentedKey = "io.opentelemetry.instrumentedCall"
    private static var delegateSwizzleKey: UInt8 = 0
    private static var loggedKey: UInt8 = 0  // Deduplication flag for hybrid approach
    private static var hasCompletionHandlerKey: UInt8 = 0  // Task created with completion handler — delegate must not log (completion has body)
    private static var setStateSwizzleKey: UInt8 = 0
    private static var urlSessionClassesSwizzled = false
    
    // Thread-safe swizzling lock - protects against concurrent swizzle attempts
    private static let swizzleLock = Lock()
    
    static let AVTaskClassList: [AnyClass] = [
        "__NSCFBackgroundAVAggregateAssetDownloadTask",
        "__NSCFBackgroundAVAssetDownloadTask",
        "__NSCFBackgroundAVAggregateAssetDownloadTaskNoChildTask"
    ].compactMap { NSClassFromString($0) }
        
    public var startedRequestSpans: [any Span] {
        var spans = [any Span]()
        URLSessionLogger.runningSpansQueue.sync {
            spans = Array(URLSessionLogger.runningSpans.values)
        }
        return spans
    }

    /// Returns the stored URLRequest for the given task id, if any (used for network capture header filtering).
    internal func getRequest(forTaskId taskId: String) -> URLRequest? {
        var request: URLRequest?
        queue.sync {
            request = requestMap[taskId]?.request
        }
        return request
    }

    /// Stores the request for the task so it can be read at response time (e.g. for header capture).
    /// - Parameters:
    ///   - ifAbsent: When `true`, skips the write if a request is already stored for `taskId` (atomic check-and-set inside the barrier). Use this when the factory path may have already stored a better (instrumented) request and you don't want to overwrite it.
    /// Also populates `nativeRequestHeadersByUrl` so the hybrid path can look up injected headers by URL.
    internal func storeRequest(_ request: URLRequest, forTaskId taskId: String, ifAbsent: Bool = false) {
        queue.sync(flags: .barrier) {
            if requestMap[taskId] == nil {
                requestMap[taskId] = NetworkRequestState()
            } else if ifAbsent {
                return  // already stored by factory path — do not overwrite
            }
            requestMap[taskId]?.setRequest(request)

            // Keep a URL-keyed copy of the headers for the hybrid path (RN/Flutter).
            // The hybrid span is reported after the native task ends, so requestMap is already
            // cleared by then — this store survives the cleanup.
            if let url = request.url?.absoluteString, let headers = request.allHTTPHeaderFields, !headers.isEmpty {
                if nativeRequestHeadersByUrl[url] == nil {
                    // New URL: evict the oldest entry first if at capacity (FIFO).
                    if nativeRequestHeadersByUrl.count >= Self.maxNativeHeadersEntries,
                       let oldest = nativeRequestHeadersKeyOrder.first {
                        nativeRequestHeadersByUrl.removeValue(forKey: oldest)
                        nativeRequestHeadersKeyOrder.removeFirst()
                    }
                    nativeRequestHeadersKeyOrder.append(url)
                }
                nativeRequestHeadersByUrl[url] = headers
            }
        }
    }

    /// Re-indexes native headers under the final (post-redirect) URL when it differs from the original.
    /// Called from URLSessionLogger.logResponse so the hybrid path can look up by the URL the JS bridge reports.
    internal func indexNativeHeadersForRedirectIfNeeded(originalUrl: String?, responseUrl: String?) {
        guard let originalUrl, let responseUrl, originalUrl != responseUrl else { return }
        queue.sync(flags: .barrier) {
            guard let headers = nativeRequestHeadersByUrl[originalUrl],
                  nativeRequestHeadersByUrl[responseUrl] == nil else { return }
            if nativeRequestHeadersByUrl.count >= Self.maxNativeHeadersEntries,
               let oldest = nativeRequestHeadersKeyOrder.first {
                nativeRequestHeadersByUrl.removeValue(forKey: oldest)
                nativeRequestHeadersKeyOrder.removeFirst()
            }
            nativeRequestHeadersByUrl[responseUrl] = headers
            nativeRequestHeadersKeyOrder.append(responseUrl)
        }
    }

    /// Returns natively-stored request headers for the given absolute URL, or nil if none recorded.
    /// Used by the hybrid path (React Native / Flutter) to obtain headers invisible to the JS interceptor.
    internal func nativeRequestHeaders(forUrl url: String) -> [String: String]? {
        var headers: [String: String]?
        queue.sync {
            headers = nativeRequestHeadersByUrl[url]
        }
        return headers
    }

    /// Returns and removes accumulated response body for the task (rule-based capture). Returns nil if none.
    /// A delegate-driven task is completed by the setState: fallback and the delegate callbacks, which can run
    /// at the same time, so those paths leave the body to URLSessionLogger, which takes it in the same step as
    /// the span. CFNetwork delivers every didReceive(data:) before such a task completes, so the body is whole
    /// by then. A completion-handler task has a single logging path and takes it directly.
    internal func takeResponseBody(forTaskId taskId: String) -> Data? {
        var data: Data?
        captureQueue.sync {
            data = responseBodyStore.removeValue(forKey: taskId)
        }
        return data
    }

    /// Whether response payload should be buffered for this task. Uses request when available, else response URL (rule resolution consistent with receivedResponse).
    /// Uses the **shared** instance's configuration so swizzled closures always see the latest options (CX-37986 fix).
    private func shouldBufferResponsePayload(request: URLRequest?, responseURL: URL?) -> Bool {
        let candidate = request ?? responseURL.map { URLRequest(url: $0) }
        guard let candidate else { return false }
        // Prefer `shared` (latest init) when present; `init` assigns `shared` before any swizzled code runs, so `self` is a safe fallback.
        let currentConfig = (Self.shared ?? self).configuration
        return currentConfig.shouldCollectResponsePayload?(candidate) == true
    }

    public init(configuration: URLSessionInstrumentationConfiguration) {
        self._configuration = configuration
        
        // Update shared instance so swizzled closures use the latest configuration (CX-37986).
        // This supports SDK reinitialization with different options (e.g. unit tests with varying networkExtraConfig).
        Self.sharedInstanceLock.lock()
        Self.sharedInstance = self
        Self.sharedInstanceLock.unlock()
        
        // Perform swizzling with thread-safety protection
        // CRITICAL: All swizzling must be thread-safe to prevent host app crashes
        Self.swizzleLock.withLockVoid {
            self.injectInNSURLClasses()
        }
    }
    
    private func injectInNSURLClasses() {
        // CRITICAL: All swizzling operations are wrapped in error handling
        // to prevent SDK from crashing the host app
        
        // Only swizzle delegate classes if explicitly provided
        if let explicitClasses = configuration.delegateClassesToInstrument, !explicitClasses.isEmpty {
            Log.d("[URLSessionInstrumentation] Swizzling \(explicitClasses.count) explicitly provided delegate classes")
            safeSwizzle(operation: "delegate classes") {
                swizzleExplicitDelegateClasses(explicitClasses)
            }
        }
        
        // Swizzle URLSession class methods only once. Subsequent SDK
        // re-initializations update the shared instance instead so the
        // existing swizzled closures pick up the latest configuration.
        guard !Self.urlSessionClassesSwizzled else { return }
        Self.urlSessionClassesSwizzled = true

        // Class discovery creates a probe task. It must run before the task-factory swizzles below,
        // or the probe is instrumented like an app request and reported as a network span.
        // Only the names are read here; resolving them may wait for the main thread, which must not
        // hold back the swizzles that do not need it.
        let taskClassNames = discoverTaskClassNames()

        if #available(OSX 10.15, iOS 13.0, watchOS 6.0, tvOS 13.0, *) {
            safeSwizzle(operation: "URLSession create task methods") {
                injectIntoNSURLSessionCreateTaskMethods()
            }
        }
        
        safeSwizzle(operation: "URLSession create task with parameters") {
            injectIntoNSURLSessionCreateTaskWithParameterMethods()
        }
        
        safeSwizzle(operation: "URLSession async data/download tasks") {
            injectIntoNSURLSessionAsyncDataAndDownloadTaskMethods()
        }
        
        safeSwizzle(operation: "URLSession async upload tasks") {
            injectIntoNSURLSessionAsyncUploadTaskMethods()
        }
        
        safeSwizzle(operation: "URLSessionTask resume()") {
            injectIntoNSURLSessionTaskResume()
        }
        
        safeSwizzle(operation: "URLSessionTask setState: (hybrid approach)") {
            injectIntoNSURLSessionTaskSetState(taskClassNames: taskClassNames)
        }
    }
    
    /// Executes a swizzling operation
    /// 
    /// IMPORTANT: Swift's do-catch cannot catch Objective-C exceptions (NSException).
    /// ObjC exceptions from runtime methods (class_getInstanceMethod, method_setImplementation, etc.)
    /// will still crash the app if thrown. However, these methods rarely throw exceptions in practice.
    /// 
    /// Defense strategy:
    /// - Use defensive nil checks before calling runtime methods
    /// - Validate method existence with class_getInstanceMethod != nil
    /// - Use class_replaceMethod which returns nil on failure (doesn't throw)
    /// - Log warnings when operations fail rather than throwing exceptions
    private func safeSwizzle(operation: String, _ block: () -> Void) {
        // Note: Cannot wrap in @try/@catch here as Swift doesn't support it
        // Objective-C exceptions will propagate and potentially crash the app
        block()
    }
    
    private func swizzleExplicitDelegateClasses(_ classes: [AnyClass]) {
        let selectors = [
            #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:)),
            #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:)),
            #selector(URLSessionDataDelegate.urlSession(_:task:didCompleteWithError:)),
            #selector(URLSessionDataDelegate.urlSession(_:dataTask:didBecome:) as (URLSessionDataDelegate) -> ((URLSession, URLSessionDataTask, URLSessionDownloadTask) -> Void)?),
            #selector(URLSessionDataDelegate.urlSession(_:dataTask:didBecome:) as (URLSessionDataDelegate) -> ((URLSession, URLSessionDataTask, URLSessionStreamTask) -> Void)?),
        ]
        
        var swizzledCount = 0
        
        for theClass in classes {
            guard class_getSuperclass(theClass) != nil else { 
                Log.w("[URLSessionInstrumentation] Skipping \(theClass) - no superclass")
                continue 
            }
            guard !class_isMetaClass(theClass) else { 
                Log.w("[URLSessionInstrumentation] Skipping \(theClass) - is metaclass")
                continue 
            }
            guard theClass != Self.self else { 
                Log.w("[URLSessionInstrumentation] Skipping \(theClass) - is self")
                continue 
            }
            guard class_conformsToProtocol(theClass, URLSessionTaskDelegate.self) ||
                    class_conformsToProtocol(theClass, URLSessionDataDelegate.self) else { 
                Log.w("[URLSessionInstrumentation] Skipping \(theClass) - doesn't conform to URLSessionDelegate protocols")
                continue 
            }
            
            // THREAD-SAFE: Check if already swizzled
            // This check is inside the lock (from init), preventing TOCTOU race conditions
            if objc_getAssociatedObject(theClass, &Self.delegateSwizzleKey) != nil {
                continue // Already swizzled, skip to prevent double-swizzling
            }
            
            // Check if class implements any of the selectors we want to swizzle
            var methodCount: UInt32 = 0
            guard let methodListPointer = class_copyMethodList(theClass, &methodCount) else { 
                Log.w("[URLSessionInstrumentation] Skipping \(theClass) - no methods found")
                continue 
            }
            defer { free(methodListPointer) }
            
            let methodList = UnsafeBufferPointer(start: methodListPointer, count: Int(methodCount))
            
            var hasTargetMethod = false
            for selector in selectors {
                if methodList.contains(where: { method_getName($0) == selector }) {
                    hasTargetMethod = true
                    break
                }
            }
            
            if hasTargetMethod {
                injectIntoDelegateClass(cls: theClass)
                objc_setAssociatedObject(theClass, &Self.delegateSwizzleKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                swizzledCount += 1
            } else {
                Log.w("[URLSessionInstrumentation] Skipping \(theClass) - no target delegate methods found")
            }
        }
        
        Log.d("[URLSessionInstrumentation] Successfully swizzled \(swizzledCount) of \(classes.count) explicit delegate classes")
    }
    
    private func injectIntoDelegateClass(cls: AnyClass) {
        // Sessions
        injectTaskDidReceiveDataIntoDelegateClass(cls: cls)
        injectTaskDidReceiveResponseIntoDelegateClass(cls: cls)
        injectTaskDidCompleteWithErrorIntoDelegateClass(cls: cls)
        injectRespondsToSelectorIntoDelegateClass(cls: cls)
        // For future use
        if #available(OSX 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *) {
            injectTaskDidFinishCollectingMetricsIntoDelegateClass(cls: cls)
        }
        
        // Data tasks
        injectDataTaskDidBecomeDownloadTaskIntoDelegateClass(cls: cls)
    }
    
    private func injectIntoNSURLSessionCreateTaskMethods() {
        let cls: AnyClass = URLSession.self
        let selectors: [Selector] = [
            #selector(URLSession.dataTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDataTask),
            #selector(URLSession.dataTask(with:) as (URLSession) -> (URL) -> URLSessionDataTask),
            #selector(URLSession.uploadTask(withStreamedRequest:)),
            #selector(URLSession.downloadTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDownloadTask),
            #selector(URLSession.downloadTask(with:) as (URLSession) -> (URL) -> URLSessionDownloadTask),
            #selector(URLSession.downloadTask(withResumeData:)),
        ]
        
        for selector in selectors {
            guard let method = class_getInstanceMethod(cls, selector) else {
                Log.e("Method \(selector) not found in \(cls)")
                continue
            }
            
            let originalIMP = method_getImplementation(method)
            let instrumentation = self
            let block: @convention(block) (URLSession, AnyObject) -> URLSessionTask = { session, argument in
                let key = "cx.reentrancy.\(selector)"
                if objc_getAssociatedObject(session, key) != nil || Self.isDelegatelessBackground(session) {
                    return unsafeBitCast(originalIMP, to: (@convention(c) (URLSession, Selector, AnyObject) -> URLSessionTask).self)(session, selector, argument)
                }
                objc_setAssociatedObject(session, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                defer { objc_setAssociatedObject(session, key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
                
                let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (URLSession, Selector, Any) -> URLSessionTask).self)
                let sessionTaskId = UUID().uuidString
                let bridged = self.bridgedArgumentForFactory(
                    selector: selector,
                    argument: argument,
                    sessionTaskId: sessionTaskId
                )

                let task = castedIMP(session, selector, bridged)
                instrumentation.setIdKey(value: sessionTaskId, for: task)
               
                if (session.delegate == nil) {
                    task.setValue(FakeDelegate(), forKey: "delegate")
                }
                
                // We want to identify background tasks
                if session.configuration.identifier != nil {
                    objc_setAssociatedObject(task, "IsBackground", true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                }
                return task
            }
            
            let swizzledIMP = imp_implementationWithBlock(block as Any)
            let typeEncoding = method_getTypeEncoding(method)
            let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle \(selector) - method may not exist or was already swizzled by another SDK")
            }
        }
    }
    
    private func isHTTPScheme(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func shouldInject(for request: URLRequest) -> Bool {
        let currentConfig = (Self.shared ?? self).configuration
        return currentConfig.shouldInjectTracingHeaders?(request) ?? true
    }

    /// Centralized request capture and logging for all swizzled URLSession request paths. Caller must pass the returned request to the original IMP, then call `setIdKey(value:sessionTaskId, for: task)` and `storeRequest(requestToUse, forTaskId: sessionTaskId)`.
    /// Pass `existingSessionTaskId` when the task id is already in scope (e.g. async path where the completion wrapper closes over it); otherwise a new id is generated.
    /// Captures request body via readRequestBody before any consumption; passes preCapturedBody so processAndLogRequest can set request_payload even when request.httpBody is nil later.
    private func prepareAndLogRequest(_ request: URLRequest, injectHeaders: Bool, existingSessionTaskId: String? = nil) -> (sessionTaskId: String, requestToUse: URLRequest) {
        let sessionTaskId = existingSessionTaskId ?? UUID().uuidString
        let (preCapturedBody, requestForSending) = NetworkCaptureRule.readRequestBody(from: request)
        let instrumentedRequest = URLSessionLogger.processAndLogRequest(
            requestForSending,
            sessionTaskId: sessionTaskId,
            instrumentation: self,
            shouldInjectHeaders: injectHeaders,
            preCapturedRequestBody: preCapturedBody
        )
        let requestToUse = instrumentedRequest ?? requestForSending
        return (sessionTaskId, requestToUse)
    }

    @discardableResult
    private func instrumentRequest(
        _ request: URLRequest,
        sessionTaskId: String,
        injectHeaders: Bool,
        preCapturedRequestBody: Data? = nil
    ) -> URLRequest? {
        URLSessionLogger.processAndLogRequest(
            request,
            sessionTaskId: sessionTaskId,
            instrumentation: self,
            shouldInjectHeaders: injectHeaders,
            preCapturedRequestBody: preCapturedRequestBody
        )
    }
    
    private func coerceToRequest(_ argument: AnyObject) -> URLRequest? {
        if let req = argument as? URLRequest { return req }
        if let reqObjc = argument as? NSURLRequest { return reqObjc as URLRequest }
        if let url = argument as? URL { return URLRequest(url: url) }
        if let urlObjc = argument as? NSURL { return URLRequest(url: urlObjc as URL) }
        return nil
    }

    private func coerceToURL(_ argument: AnyObject) -> URL? {
        if let url = argument as? URL { return url }
        if let urlObjc = argument as? NSURL { return urlObjc as URL }
        if let req = argument as? URLRequest { return req.url }
        if let reqObjc = argument as? NSURLRequest { return reqObjc.url }
        return nil
    }
    
    private enum TaskFactoryOverload {
        case urlRequest        // dataTask(with: URLRequest), downloadTask(with: URLRequest), uploadTask(withStreamedRequest:)
        case url               // dataTask(with: URL), downloadTask(with: URL)
        case resumeData        // downloadTask(withResumeData:)
        case unknown
    }

    private func overloadKind(for selector: Selector) -> TaskFactoryOverload {
        if selector == #selector(URLSession.dataTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDataTask) ||
           selector == #selector(URLSession.downloadTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDownloadTask) ||
           selector == #selector(URLSession.uploadTask(withStreamedRequest:)) {
            return .urlRequest
        }
        if selector == #selector(URLSession.dataTask(with:) as (URLSession) -> (URL) -> URLSessionDataTask) ||
           selector == #selector(URLSession.downloadTask(with:) as (URLSession) -> (URL) -> URLSessionDownloadTask) {
            return .url
        }
        if selector == #selector(URLSession.downloadTask(withResumeData:)) {
            return .resumeData
        }
        return .unknown
    }
    
    private func bridgedArgumentForFactory(
        selector: Selector,
        argument: AnyObject,
        sessionTaskId: String
    ) -> AnyObject {
        switch overloadKind(for: selector) {

        case .urlRequest:
            // Signature expects NSURLRequest*
            if let originalReq = coerceToRequest(argument) {
                let inject = shouldInject(for: originalReq)
                let (_, requestToUse) = prepareAndLogRequest(originalReq, injectHeaders: inject, existingSessionTaskId: sessionTaskId)
                // Store now so receivedResponse can read injected headers (e.g. traceparent).
                // The resume swizzle only stores when requestMap is still empty, so this wins.
                storeRequest(requestToUse, forTaskId: sessionTaskId)
                return requestToUse as NSURLRequest
            }
            // Fallback: forward as-is
            return argument

        case .url:
            // Signature expects NSURL*
            // We cannot return a request here, so pre-log/inject via a temporary request if http(s)
            if let url = coerceToURL(argument) {
                if isHTTPScheme(url) {
                    let tempReq = URLRequest(url: url)
                    let inject = shouldInject(for: tempReq)
                    _ = instrumentRequest(tempReq, sessionTaskId: sessionTaskId, injectHeaders: inject)
                }
                return (url as NSURL)
            }
            // Fallback: forward as-is
            return argument

        case .resumeData:
            // Signature expects NSData*
            if let data = argument as? Data {
                return data as NSData
            }
            return argument

        case .unknown:
            return argument
        }
    }
    
    private func injectIntoNSURLSessionCreateTaskWithParameterMethods() {
        typealias UploadWithDataIMP = @convention(c) (URLSession, Selector, URLRequest, Data?) -> URLSessionTask
        typealias UploadWithFileIMP = @convention(c) (URLSession, Selector, URLRequest, URL) -> URLSessionTask
        
        let cls: AnyClass = URLSession.self
        
        // MARK: Swizzle `uploadTask(with:from:)`
        if let method = class_getInstanceMethod(cls, #selector(URLSession.uploadTask(with:from:))) {
            let originalIMP = method_getImplementation(method)
            let imp = unsafeBitCast(originalIMP, to: UploadWithDataIMP.self)
            
            let block: @convention(block) (URLSession, URLRequest, Data?) -> URLSessionTask = { [weak self] session, request, data in
                guard let instrumentation = self, !Self.isDelegatelessBackground(session) else {
                    return imp(session, #selector(URLSession.uploadTask(with:from:)), request, data)
                }
                let (sessionTaskId, requestToUse) = instrumentation.prepareAndLogRequest(request, injectHeaders: true)
                let task = imp(session, #selector(URLSession.uploadTask(with:from:)), requestToUse, data)
                instrumentation.setIdKey(value: sessionTaskId, for: task)
                instrumentation.storeRequest(requestToUse, forTaskId: sessionTaskId)
                return task
            }
            let swizzledIMP = imp_implementationWithBlock(block)
            let typeEncoding = method_getTypeEncoding(method)
            let previousIMP = class_replaceMethod(cls, #selector(URLSession.uploadTask(with:from:)), swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle uploadTask(with:from:) - method may not exist or was already swizzled by another SDK")
            }
        }
        
        // MARK: Swizzle `uploadTask(with:fromFile:)`
        if let method = class_getInstanceMethod(cls, #selector(URLSession.uploadTask(with:fromFile:))) {
            let originalIMP = method_getImplementation(method)
            let imp = unsafeBitCast(originalIMP, to: UploadWithFileIMP.self)
            
            let block: @convention(block) (URLSession, URLRequest, URL) -> URLSessionTask = { [weak self] session, request, fileURL in
                guard let instrumentation = self, !Self.isDelegatelessBackground(session) else {
                    return imp(session, #selector(URLSession.uploadTask(with:fromFile:)), request, fileURL)
                }
                let (sessionTaskId, requestToUse) = instrumentation.prepareAndLogRequest(request, injectHeaders: true)
                let task = imp(session, #selector(URLSession.uploadTask(with:fromFile:)), requestToUse, fileURL)
                instrumentation.setIdKey(value: sessionTaskId, for: task)
                instrumentation.storeRequest(requestToUse, forTaskId: sessionTaskId)
                return task
            }
            let swizzledIMP = imp_implementationWithBlock(block)
            let typeEncoding = method_getTypeEncoding(method)
            let previousIMP = class_replaceMethod(cls, #selector(URLSession.uploadTask(with:fromFile:)), swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle uploadTask(with:fromFile:) - method may not exist or was already swizzled by another SDK")
            }
        }
    }
    
    private func injectIntoNSURLSessionAsyncDataAndDownloadTaskMethods() {
        let cls: AnyClass = URLSession.self
        [
            #selector(URLSession.dataTask(with:completionHandler:) as (URLSession) -> (URLRequest, @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask),
            #selector(URLSession.dataTask(with:completionHandler:) as (URLSession) -> (URL, @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask),
            #selector(URLSession.downloadTask(with:completionHandler:) as (URLSession) -> (URLRequest, @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask),
            #selector(URLSession.downloadTask(with:completionHandler:) as (URLSession) -> (URL, @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask),
            #selector(URLSession.downloadTask(withResumeData:completionHandler:)),
        ].forEach {
            let selector = $0
            guard let original = class_getInstanceMethod(cls, selector) else {
                return
            }
            // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
            let originalIMP = method_getImplementation(original)
            
            let block: @convention(block) (URLSession, AnyObject, ((Any?, URLResponse?, Error?) -> Void)?) -> URLSessionTask = { session, argument, completion in
                
                if let url = argument as? URL {
                    let request = URLRequest(url: url)
                    
                    if self.shouldInject(for: request) {
                        if selector == #selector(URLSession.dataTask(with:completionHandler:) as (URLSession) -> (URL, @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask) {
                            if let completion = completion {
                                return session.dataTask(with: request, completionHandler: completion)
                            } else {
                                return session.dataTask(with: request)
                            }
                        } else {
                            if let completion = completion {
                                return session.downloadTask(with: request, completionHandler: completion)
                            } else {
                                return session.downloadTask(with: request)
                            }
                        }
                    }
                }
                
                let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (URLSession, Selector, Any, ((Any?, URLResponse?, Error?) -> Void)?) -> URLSessionDataTask).self)
                var task: URLSessionTask!
                let sessionTaskId = UUID().uuidString
                
                var completionBlock = completion
                
                if completionBlock != nil {
                    if objc_getAssociatedObject(argument, &idKey) == nil {
                        let completionWrapper: (Any?, URLResponse?, Error?) -> Void = { object, response, error in
                            let drained = self.takeResponseBody(forTaskId: sessionTaskId)
                            let body = object ?? drained
                            if error != nil {
                                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                                #if DEBUG
                                Log.testLog("[URLSessionInstrumentation] Logging error for taskId: \(sessionTaskId), status: \(status)")
                                #endif
                                URLSessionLogger.logError(error!, dataOrFile: body, statusCode: status, instrumentation: self, sessionTaskId: sessionTaskId)
                            } else {
                                if let response = response {
                                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                                    #if DEBUG
                                    Log.testLog("[URLSessionInstrumentation] Logging response for taskId: \(sessionTaskId), status: \(status)")
                                    #endif
                                    URLSessionLogger.logResponse(response, dataOrFile: body, instrumentation: self, sessionTaskId: sessionTaskId)
                                }
                            }
                            // Clean up requestMap to prevent memory leak
                            self.queue.sync(flags: .barrier) {
                                self.requestMap[sessionTaskId] = nil
                            }
                            // Mark as logged to prevent duplicate in setState: fallback
                            objc_setAssociatedObject(task, &Self.loggedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                            
                            if let completion = completion {
                                completion(object, response, error)
                            } else {
                                (session.delegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didCompleteWithError: error)
                            }
                        }
                        completionBlock = completionWrapper
                    }
                }
                
                if let request = argument as? URLRequest, objc_getAssociatedObject(argument, &idKey) == nil {
                    let (_, requestToUse) = self.prepareAndLogRequest(request, injectHeaders: true, existingSessionTaskId: sessionTaskId)
                    task = castedIMP(session, selector, requestToUse, completionBlock)
                    self.storeRequest(requestToUse, forTaskId: sessionTaskId)
                    objc_setAssociatedObject(task, &Self.hasCompletionHandlerKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                } else {
                    task = castedIMP(session, selector, argument, completionBlock)
                    if objc_getAssociatedObject(argument, &idKey) == nil,
                       let currentRequest = task.currentRequest {
                        URLSessionLogger.processAndLogRequest(currentRequest, sessionTaskId: sessionTaskId, instrumentation: self, shouldInjectHeaders: false)
                        self.storeRequest(currentRequest, forTaskId: sessionTaskId)
                    }
                    if completionBlock != nil {
                        objc_setAssociatedObject(task, &Self.hasCompletionHandlerKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                    }
                }
                self.setIdKey(value: sessionTaskId, for: task)
                return task
            }
            let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
            let typeEncoding = method_getTypeEncoding(original)
            let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle \(selector) - method may not exist or was already swizzled by another SDK")
            }
        }
    }
    
    private func injectIntoNSURLSessionAsyncUploadTaskMethods() {
        let cls: AnyClass = URLSession.self
        [
            #selector(URLSession.uploadTask(with:from:completionHandler:)),
            #selector(URLSession.uploadTask(with:fromFile:completionHandler:)),
        ].forEach {
            let selector = $0
            guard let original = class_getInstanceMethod(cls, selector) else {
                return
            }
            // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
            let originalIMP = method_getImplementation(original)
            
            let block: @convention(block) (URLSession, URLRequest, AnyObject, ((Any?, URLResponse?, Error?) -> Void)?) -> URLSessionTask = { session, request, argument, completion in
                
                let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (URLSession, Selector, URLRequest, AnyObject, ((Any?, URLResponse?, Error?) -> Void)?) -> URLSessionDataTask).self)
                
                var task: URLSessionTask!
                let sessionTaskId = UUID().uuidString
                
                var completionBlock = completion
                if objc_getAssociatedObject(argument, &idKey) == nil {
                    let completionWrapper: (Any?, URLResponse?, Error?) -> Void = { object, response, error in
                        let drained = self.takeResponseBody(forTaskId: sessionTaskId)
                        let body = object ?? drained
                        if error != nil {
                            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                            #if DEBUG
                            Log.testLog("[URLSessionInstrumentation] Logging error for taskId: \(sessionTaskId), status: \(status)")
                            #endif
                            URLSessionLogger.logError(error!, dataOrFile: body, statusCode: status, instrumentation: self, sessionTaskId: sessionTaskId)
                        } else {
                            if let response = response {
                                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                                #if DEBUG
                                Log.testLog("[URLSessionInstrumentation] Logging response for taskId: \(sessionTaskId), status: \(status)")
                                #endif
                                URLSessionLogger.logResponse(response, dataOrFile: body, instrumentation: self, sessionTaskId: sessionTaskId)
                            }
                        }
                        // Clean up requestMap to prevent memory leak
                        self.queue.sync(flags: .barrier) {
                            self.requestMap[sessionTaskId] = nil
                        }
                        // Mark as logged to prevent duplicate in setState: fallback
                        objc_setAssociatedObject(task, &Self.loggedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                        
                        if let completion = completion {
                            completion(object, response, error)
                        } else {
                            (session.delegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didCompleteWithError: error)
                        }
                    }
                    completionBlock = completionWrapper
                }
                
                let (sid, requestToUse) = self.prepareAndLogRequest(request, injectHeaders: true, existingSessionTaskId: sessionTaskId)
                task = castedIMP(session, selector, requestToUse, argument, completionBlock)
                self.storeRequest(requestToUse, forTaskId: sid)
                objc_setAssociatedObject(task, &Self.hasCompletionHandlerKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                self.setIdKey(value: sid, for: task)
                return task
            }
            let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
            let typeEncoding = method_getTypeEncoding(original)
            let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle \(selector) - method may not exist or was already swizzled by another SDK")
            }
        }
    }

    private static var resumeSwizzleKey: UInt8 = 0
    
    private func injectIntoNSURLSessionTaskResume() {
        typealias ResumeIMPType = @convention(c) (AnyObject, Selector) -> Void
        var methodsToSwizzle = [(cls: AnyClass, sel: Selector, method: Method)]()
        
        // Helper: Adds method for class + selector if it exists
        func appendMethodIfExists(for cls: AnyClass, selector: Selector) {
            if let method = class_getInstanceMethod(cls, selector) {
                methodsToSwizzle.append((cls, selector, method))
            }
        }
        
        // Swizzle URLSessionTask
        appendMethodIfExists(for: URLSessionTask.self, selector: #selector(URLSessionTask.resume))
        
        // Swizzle internal Apple class (if exists)
        if let cfURLSession = NSClassFromString("__NSCFURLSessionTask") {
            appendMethodIfExists(for: cfURLSession, selector: NSSelectorFromString("resume"))
        }
        
        // Auto-detect and swizzle AFNetworking (if used) - no class scanning needed
        if let afManagerClass = NSClassFromString("AFURLSessionManager") {
            appendMethodIfExists(for: afManagerClass, selector: NSSelectorFromString("af_resume"))
            
            // Also check for AFHTTPSessionManager (subclass of AFURLSessionManager)
            if let afHTTPManagerClass = NSClassFromString("AFHTTPSessionManager") {
                appendMethodIfExists(for: afHTTPManagerClass, selector: NSSelectorFromString("af_resume"))
            }
        }
        
        for (cls, selector, method) in methodsToSwizzle {
            
            // ✅ Safety check: ensure method signature is void-return, no args
            // Accept variations like "v@:" or "v16@0:8" (with frame size info)
            guard let typeEncoding = method_getTypeEncoding(method) else {
                continue
            }
            let encoding = String(cString: typeEncoding)
            // Check if it's a void return method with no arguments (may include frame size info)
            guard encoding.starts(with: "v") && encoding.contains("@") && encoding.contains(":") else {
                continue
            }
            
            let originalIMP = method_getImplementation(method)
            
            let block: @convention(block) (AnyObject) -> Void = { [weak self] task in
                let original: ResumeIMPType = unsafeBitCast(originalIMP, to: ResumeIMPType.self)
                guard let self = self else {
                    original(task, selector)
                    return
                }

                // Call hook
                if let urlSessionTask = task as? URLSessionTask {
                    self.urlSessionTaskWillResume(urlSessionTask)
                }

                objc_setAssociatedObject(task, &Self.resumeSwizzleKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                // Call original implementation
                original(task, selector)

                objc_setAssociatedObject(task, &Self.resumeSwizzleKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            
            let swizzledIMP = imp_implementationWithBlock(block as Any)
            let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle resume on \(cls) - method may not exist or was already swizzled by another SDK")
            }
        }
    }
    
    // MARK: - Hybrid Approach: setState: Swizzling for Universal Coverage
    
    /// Phase 2 of task class discovery: converts the names from `discoverTaskClassNames()` to classes
    /// on the main thread (prevents +initialize issues)
    /// THREAD-SAFE: Called within swizzleLock, protected from concurrent access
    ///
    /// - Important: **Must be called on main thread** for optimal performance
    /// - Calling from background thread will block until main thread is available
    private func resolveTaskClasses(named classNames: [String]) -> [AnyClass] {
        // CRITICAL: NSClassFromString must be called on main thread
        // Calling NSClassFromString off main thread can trigger +initialize → CRASH or undefined behavior
        if Thread.isMainThread {
            // Best case - already on main thread
            return classNames.compactMap { NSClassFromString($0) }
        } else {
            Log.w("[URLSessionInstrumentation] CRITICAL: SDK initialized off main thread - dispatching to main (may block). Please initialize on main thread to avoid performance issues.")
            
            // In production: Gracefully handle by dispatching sync
            // This ensures correctness even if it blocks
            return DispatchQueue.main.sync {
                return classNames.compactMap { NSClassFromString($0) }
            }
        }
    }
    
    /// Phase 1: Discover class names using safe instance-based approach
    /// Returns class NAMES (strings) which are safe to work with on any thread
    /// Based on AFNetworking approach - battle-tested since 2015
    private func discoverTaskClassNames() -> [String] {
        // SAFETY: Create a temporary session with ephemeral configuration
        // This is safe - no network calls are made, just class discovery
        let configuration = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: configuration)
        
        // SAFETY: Create a dummy task to discover its actual class (use valid URL)
        // No network request is actually sent, this is just for class discovery
        // NetworkInstrumentationUITests checks no log reports this host; keep the two in step.
        guard let dummyURL = URL(string: "https://example.com") else {
            Log.w("[URLSessionInstrumentation] Failed to create URL for class discovery")
            return []
        }
        let dummyTask = session.dataTask(with: dummyURL)
        
        // SAFETY: Always cleanup session resources, even if discovery fails
        defer {
            dummyTask.cancel()
            session.finishTasksAndInvalidate()
        }
        
        var currentClass: AnyClass? = type(of: dummyTask)
        var result: [String] = []  // Store NAMES, not class objects (industry best practice)
        let setStateSelector = NSSelectorFromString("setState:")
        
        // Traverse the class hierarchy from the task's actual class up to NSObject
        // Collect all class NAMES until we reach the base class or run out of hierarchy
        while let cls = currentClass {
            let className = NSStringFromClass(cls)  // ✅ NSStringFromClass is always safe
            
            // Check if this class has setState: method
            if let method = class_getInstanceMethod(cls, setStateSelector) {
                // Get superclass to compare implementations
                if let superClass = class_getSuperclass(cls),
                   let superMethod = class_getInstanceMethod(superClass, setStateSelector) {
                    
                    let classIMP = method_getImplementation(method)
                    let superIMP = method_getImplementation(superMethod)
                    
                    // Only add if this class has its own implementation (not inherited)
                    if classIMP != superIMP {
                        result.append(className)  // Store NAME, not class object
                    }
                } else {
                    // This is the base class or can't find superclass method - add it and stop
                    result.append(className)  // Store NAME, not class object
                    break
                }
            } else {
                break
            }
            
            // Move up the hierarchy
            currentClass = class_getSuperclass(cls)
        }
        
        return result
    }
    
    /// Swizzles setState: on discovered task classes for universal coverage (Alamofire, AFNetworking, etc.)
    /// This provides fallback logging when completion handlers or delegates don't fire
    private func injectIntoNSURLSessionTaskSetState(taskClassNames: [String]) {
        let classesToSwizzle = resolveTaskClasses(named: taskClassNames)
        
        guard !classesToSwizzle.isEmpty else {
            Log.w("[URLSessionInstrumentation] No task classes discovered for setState: swizzling")
            Log.w("[URLSessionInstrumentation] Third-party library fallback (Alamofire, etc.) may not work")
            return
        }
        
        Log.d("[URLSessionInstrumentation] Discovered \(classesToSwizzle.count) task classes for setState: swizzling")
        
        typealias SetStateIMPType = @convention(c) (AnyObject, Selector, URLSessionTask.State) -> Void
        let selector = NSSelectorFromString("setState:")
        
        for cls in classesToSwizzle {
            guard let method = class_getInstanceMethod(cls, selector) else {
                continue
            }
            
            // THREAD-SAFE: Check if already swizzled for this class
            // This check is inside the lock (from init), preventing TOCTOU race conditions
            if objc_getAssociatedObject(cls, &Self.setStateSwizzleKey) != nil {
                continue // Already swizzled, skip to prevent double-swizzling
            }
            
            let originalIMP = method_getImplementation(method)
            let instrumentation = self
            
            let block: @convention(block) (AnyObject, URLSessionTask.State) -> Void = { task, state in
                // Call original implementation first
                let originalFunc = unsafeBitCast(originalIMP, to: SetStateIMPType.self)
                originalFunc(task, selector, state)
                
                // Handle completion state for fallback logging
                if state == .completed, let urlTask = task as? URLSessionTask {
                    instrumentation.urlSessionTaskDidChangeState(urlTask, newState: state)
                }
            }
            
            let swizzledIMP = imp_implementationWithBlock(block as Any)
            let typeEncoding = method_getTypeEncoding(method)
            let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
            if previousIMP == nil {
                Log.w("[URLSessionInstrumentation] Failed to swizzle setState: on \(cls) - method may not exist or was already swizzled by another SDK")
            }
            
            // Mark as swizzled
            objc_setAssociatedObject(cls, &Self.setStateSwizzleKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }
    
    /// Called when task state changes to .completed - provides fallback logging for third-party libraries
    internal func urlSessionTaskDidChangeState(_ task: URLSessionTask, newState: URLSessionTask.State) {
        guard newState == .completed else { return }
        
        // Check if already logged by completion handler or delegate
        if objc_getAssociatedObject(task, &Self.loggedKey) != nil {
            return // Already logged, skip to avoid duplicates
        }
        
        // Fallback logging for tasks not captured by completion handlers or delegates
        // This handles Alamofire, AFNetworking, and other libraries
        logTaskCompletionFallback(task)
        
        // Mark as logged
        objc_setAssociatedObject(task, &Self.loggedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    
    /// Fallback logging method when completion handler or delegate didn't fire
    /// Provides basic instrumentation data (status, error, duration) without metrics or payload
    private func logTaskCompletionFallback(_ task: URLSessionTask) {
        guard let taskId = objc_getAssociatedObject(task, &idKey) as? String else {
            return // Task not tracked by us
        }
        if objc_getAssociatedObject(task, &Self.hasCompletionHandlerKey) != nil {
            return // Completion handler will log (with response body); avoid logging here without body
        }
        var requestState: NetworkRequestState?
        queue.sync(flags: .barrier) {
            requestState = requestMap[taskId]
            // Do not remove from map yet — logResponse calls getRequest(forTaskId:) so request headers can be captured in receivedResponse
        }
        
        // The rule-based body stays in the store for whichever path claims the span (see takeResponseBody).
        let responseData = requestState?.dataProcessed
        // Log with basic data available from task
        if let error = task.error {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] Fallback logging error for taskId: \(taskId), status: \(status)")
            #endif
            URLSessionLogger.logError(error, dataOrFile: responseData, statusCode: status, instrumentation: self, sessionTaskId: taskId)
        } else if let response = task.response {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] Fallback logging response for taskId: \(taskId), status: \(status)")
            #endif
            URLSessionLogger.logResponse(response, dataOrFile: responseData, instrumentation: self, sessionTaskId: taskId)
        }
        
        // Clean up after logging so receivedResponse had a chance to read the request for header capture
        queue.sync(flags: .barrier) {
            requestMap[taskId] = nil
        }
    }
    
    // MARK: - Delegate methods
    private func injectTaskDidReceiveDataIntoDelegateClass(cls: AnyClass) {
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:))
        guard let original = class_getInstanceMethod(cls, selector) else {
            return
        }
        // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
        let originalIMP = method_getImplementation(original)
        let block: @convention(block) (Any, URLSession, URLSessionDataTask, Data) -> Void = { object, session, dataTask, data in
            if objc_getAssociatedObject(session, &idKey) == nil {
                self.urlSession(session, dataTask: dataTask, didReceive: data)
            }
            let key = String(selector.hashValue)
            objc_setAssociatedObject(session, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (Any, Selector, URLSession, URLSessionDataTask, Data) -> Void).self)
            castedIMP(object, selector, session, dataTask, data)
            objc_setAssociatedObject(session, key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
        let typeEncoding = method_getTypeEncoding(original)
        let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
        if previousIMP == nil {
            Log.w("[URLSessionInstrumentation] Failed to swizzle urlSession(_:dataTask:didReceive:) on \(cls) - method may not exist or was already swizzled by another SDK")
        }
    }
    
    private func injectTaskDidReceiveResponseIntoDelegateClass(cls: AnyClass) {
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:))
        guard let original = class_getInstanceMethod(cls, selector) else {
            return
        }
        // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
        let originalIMP = method_getImplementation(original)
        let block: @convention(block) (Any, URLSession, URLSessionDataTask, URLResponse, @escaping (URLSession.ResponseDisposition) -> Void) -> Void = { object, session, dataTask, response, completion in
            if objc_getAssociatedObject(session, &idKey) == nil {
                self.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completion)
            }
            let key = String(selector.hashValue)
            objc_setAssociatedObject(session, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (Any, Selector, URLSession, URLSessionDataTask, URLResponse, @escaping (URLSession.ResponseDisposition) -> Void) -> Void).self)
            castedIMP(object, selector, session, dataTask, response, completion)
            objc_setAssociatedObject(session, key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
        let typeEncoding = method_getTypeEncoding(original)
        let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
        if previousIMP == nil {
            Log.w("[URLSessionInstrumentation] Failed to swizzle urlSession(_:dataTask:didReceive:completionHandler:) on \(cls) - method may not exist or was already swizzled by another SDK")
        }
    }
    
    private func injectTaskDidCompleteWithErrorIntoDelegateClass(cls: AnyClass) {
        let selector = #selector(URLSessionDataDelegate.urlSession(_:task:didCompleteWithError:))
        guard let original = class_getInstanceMethod(cls, selector) else {
            return
        }
        // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
        let originalIMP = method_getImplementation(original)
        let instrumentation = self
        let block: @convention(block) (Any, URLSession, URLSessionTask, Error?) -> Void = { object, session, task, error in
            if objc_getAssociatedObject(session, &idKey) == nil {
                instrumentation.urlSession(session, task: task, didCompleteWithError: error)
            }
            let key = String(selector.hashValue)
            objc_setAssociatedObject(session, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (Any, Selector, URLSession, URLSessionTask, Error?) -> Void).self)
            castedIMP(object, selector, session, task, error)
            objc_setAssociatedObject(session, key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
        let typeEncoding = method_getTypeEncoding(original)
        let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
        if previousIMP == nil {
            Log.w("[URLSessionInstrumentation] Failed to swizzle urlSession(_:task:didCompleteWithError:) on \(cls) - method may not exist or was already swizzled by another SDK")
        }
    }
    
    private func injectTaskDidFinishCollectingMetricsIntoDelegateClass(cls: AnyClass) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didFinishCollecting:))
        guard let original = class_getInstanceMethod(cls, selector) else {
            let block: @convention(block) (Any, URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void = { _, session, task, metrics in
                self.urlSession(session, task: task, didFinishCollecting: metrics)
            }
            let imp = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
            class_addMethod(cls, selector, imp, "@@@")
            return
        }
        // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
        let originalIMP = method_getImplementation(original)
        let block: @convention(block) (Any, URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void = { object, session, task, metrics in
            if objc_getAssociatedObject(session, &idKey) == nil {
                self.urlSession(session, task: task, didFinishCollecting: metrics)
            }
            let key = String(selector.hashValue)
            objc_setAssociatedObject(session, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (Any, Selector, URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void).self)
            castedIMP(object, selector, session, task, metrics)
            objc_setAssociatedObject(session, key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
        let typeEncoding = method_getTypeEncoding(original)
        let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
        if previousIMP == nil {
            Log.w("[URLSessionInstrumentation] Failed to swizzle urlSession(_:task:didFinishCollecting:) on \(cls) - method may not exist or was already swizzled by another SDK")
        }
    }
    
    func injectRespondsToSelectorIntoDelegateClass(cls: AnyClass) {
        let selector = #selector(NSObject.responds(to:))
        guard let original = class_getInstanceMethod(cls, selector),
              InstrumentationUtils.instanceRespondsAndImplements(cls: cls, selector: selector)
        else {
            return
        }
        
        // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
        let originalIMP = method_getImplementation(original)
        let block: @convention(block) (Any, Selector) -> Bool = { object, respondsTo in
            if respondsTo == #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:)) {
                return true
            }
            let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (Any, Selector, Selector) -> Bool).self)
            return castedIMP(object, selector, respondsTo)
        }
        let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
        let typeEncoding = method_getTypeEncoding(original)
        let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
        if previousIMP == nil {
            Log.w("[URLSessionInstrumentation] Failed to swizzle responds(to:) on \(cls) - method may not exist or was already swizzled by another SDK")
        }
    }
    
    private func injectDataTaskDidBecomeDownloadTaskIntoDelegateClass(cls: AnyClass) {
#if swift(<5.7)
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didBecome:)! as (URLSessionDataDelegate) -> (URLSession, URLSessionDataTask, URLSessionDownloadTask) -> Void)
#else
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didBecome:) as (URLSessionDataDelegate) -> ((URLSession, URLSessionDataTask, URLSessionDownloadTask) -> Void)?)
#endif
        guard let original = class_getInstanceMethod(cls, selector) else {
            return
        }
        // CRITICAL: Get original IMP BEFORE creating block to prevent nil crash
        let originalIMP = method_getImplementation(original)
        let block: @convention(block) (Any, URLSession, URLSessionDataTask, URLSessionDownloadTask) -> Void = { object, session, dataTask, downloadTask in
            if objc_getAssociatedObject(session, &idKey) == nil {
                self.urlSession(session, dataTask: dataTask, didBecome: downloadTask)
            }
            let key = String(selector.hashValue)
            objc_setAssociatedObject(session, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            let castedIMP = unsafeBitCast(originalIMP, to: (@convention(c) (Any, Selector, URLSession, URLSessionDataTask, URLSessionDownloadTask) -> Void).self)
            castedIMP(object, selector, session, dataTask, downloadTask)
            objc_setAssociatedObject(session, key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        let swizzledIMP = imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self))
        let typeEncoding = method_getTypeEncoding(original)
        let previousIMP = class_replaceMethod(cls, selector, swizzledIMP, typeEncoding)
        if previousIMP == nil {
            Log.w("[URLSessionInstrumentation] Failed to swizzle urlSession(_:dataTask:didBecome:) on \(cls) - method may not exist or was already swizzled by another SDK")
        }
    }
    
    // URLSessionTask methods
    internal func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let taskId = objc_getAssociatedObject(dataTask, &idKey) as? String else {
            return
        }
        var request: URLRequest?
        queue.sync {
            request = requestMap[taskId]?.request
        }
        let dataCopy = data
        let shouldBuffer = shouldBufferResponsePayload(request: request, responseURL: dataTask.response?.url)
        if shouldBuffer {
            captureQueue.async(flags: .barrier) {
                let existing = self.responseBodyStore[taskId] ?? Data()
                let newCount = existing.count + dataCopy.count
                if newCount > Self.maxResponseBodyStoreBytes {
                    self.responseBodyStore.removeValue(forKey: taskId)
                    return
                }
                if self.responseBodyStore[taskId] == nil {
                    self.responseBodyStore[taskId] = Data()
                }
                self.responseBodyStore[taskId]?.append(dataCopy)
            }
            return
        }
        if request == nil, configuration.shouldCollectResponsePayload != nil {
            Log.d("[URLSessionInstrumentation] didReceive data: request nil for taskId \(taskId), response payload capture skipped (timing?)")
        }
        guard configuration.shouldRecordPayload?(session) ?? false else { return }
        queue.async(flags: .barrier) {
            if (self.requestMap[taskId]?.request) != nil {
                self.createRequestState(for: taskId)
                if self.requestMap[taskId]?.dataProcessed == nil {
                    self.requestMap[taskId]?.dataProcessed = Data()
                }
                self.requestMap[taskId]?.dataProcessed?.append(dataCopy)
            }
        }
    }
    
    private func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let taskId = objc_getAssociatedObject(dataTask, &idKey) as? String else {
            return
        }
        var request: URLRequest?
        queue.sync {
            request = requestMap[taskId]?.request
        }
        let shouldBuffer = shouldBufferResponsePayload(request: request, responseURL: response.url)
        if shouldBuffer {
            captureQueue.async(flags: .barrier) {
                if self.responseBodyStore[taskId] == nil {
                    self.responseBodyStore[taskId] = Data()
                }
                if response.expectedContentLength >= 0 {
                    let cap = min(Int(response.expectedContentLength), Self.maxResponseBodyStoreBytes)
                    self.responseBodyStore[taskId]?.reserveCapacity(cap)
                }
            }
            // completionHandler is invoked by the original delegate after the swizzle returns.
            return
        }
        guard configuration.shouldRecordPayload?(session) ?? false else { return }
        queue.async(flags: .barrier) {
            if (self.requestMap[taskId]?.request) != nil {
                self.createRequestState(for: taskId)
                if response.expectedContentLength < 0 {
                    self.requestMap[taskId]?.dataProcessed = Data()
                } else {
                    self.requestMap[taskId]?.dataProcessed = Data(capacity: Int(response.expectedContentLength))
                }
            }
        }
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let taskId = objc_getAssociatedObject(task, &idKey) as? String else {
            return
        }
        if objc_getAssociatedObject(task, &Self.hasCompletionHandlerKey) != nil {
            return
        }
        var requestState: NetworkRequestState?
        queue.sync(flags: .barrier) {
            requestState = requestMap[taskId]
            // Do not remove from map yet — logResponse/logError need getRequest(forTaskId:) for request header capture
        }
        // The rule-based body stays in the store for whichever path claims the span (see takeResponseBody).
        let responseData = requestState?.dataProcessed
        if let error = error {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] Logging error for taskId: \(taskId), status: \(status)")
            #endif
            URLSessionLogger.logError(error, dataOrFile: responseData, statusCode: status, instrumentation: self, sessionTaskId: taskId)
        } else if let response = task.response {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] Logging response for taskId: \(taskId), status: \(status)")
            #endif
            URLSessionLogger.logResponse(response, dataOrFile: responseData, instrumentation: self, sessionTaskId: taskId)
        }

        // Clean up after logging so receivedResponse had a chance to read the request for header capture
        queue.sync(flags: .barrier) {
            requestMap[taskId] = nil
        }
        // Mark as logged to prevent duplicate in setState: fallback
        objc_setAssociatedObject(task, &Self.loggedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask) {
        guard let taskId = objc_getAssociatedObject(dataTask, &idKey) as? String else {
            return
        }
        setIdKey(value: taskId, for: downloadTask)
    }
    
    internal func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let taskId = objc_getAssociatedObject(task, &idKey) as? String else {
            return
        }
        var requestState: NetworkRequestState?
        queue.sync(flags: .barrier) {
            requestState = requestMap[taskId]
            // Do not remove from map yet — logResponse/logError need getRequest(forTaskId:) for request header capture
        }
        
        guard requestState?.request != nil else {
            return
        }
        if objc_getAssociatedObject(task, &Self.hasCompletionHandlerKey) != nil {
            return
        }
        // The rule-based body stays in the store for whichever path claims the span (see takeResponseBody).
        let responseData = requestState?.dataProcessed
        /// Code for instrumenting collection should be written here
        if let error = task.error {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] Logging error for taskId: \(taskId), status: \(status)")
            #endif
            URLSessionLogger.logError(error, dataOrFile: responseData, statusCode: status, instrumentation: self, sessionTaskId: taskId)
        } else if let response = task.response {
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] Logging response for taskId: \(taskId), status: \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            #endif
            URLSessionLogger.logResponse(response, dataOrFile: responseData, instrumentation: self, sessionTaskId: taskId)
        }
        
        // Clean up after logging so receivedResponse had a chance to read the request for header capture
        queue.sync(flags: .barrier) {
            requestMap[taskId] = nil
        }
        // Mark as logged to prevent duplicate in setState: fallback
        objc_setAssociatedObject(task, &Self.loggedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    
    /// A background session rejects a task-level delegate (NSGenericException, aborting the app), and
    /// without a session delegate its tasks report completion to no one, so a span started for them never ends.
    private static func isDelegatelessBackground(_ session: URLSession?) -> Bool {
        guard let session = session else { return false }
        return session.delegate == nil && session.configuration.identifier != nil
    }

    private func urlSessionTaskWillResume(_ task: URLSessionTask) {
      // AV Asset Tasks cannot be auto instrumented, they dont include request attributes, skip them
      guard !Self.AVTaskClassList.contains(where: { task.isKind(of: $0) }) else {
        return
      }

      if task.responds(to: NSSelectorFromString("session")), Self.isDelegatelessBackground(task.value(forKey: "session") as? URLSession) {
        return
      }

      // We cannot instrument async background tasks because they crash if you assign a delegate
      if #available(OSX 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *) {
        if objc_getAssociatedObject(task, "IsBackground") is Bool {
          guard Task.basePriority == nil else {
            return
          }
        }
      }

      let taskId = idKeyForTask(task)
      if let request = task.currentRequest {
        // CRITICAL: Inject headers BEFORE task runs (industry-standard approach)
        // This is the ONLY safe time to modify the request - headers cannot be injected later
        let shouldInject = shouldInject(for: request)
        let instrumentedRequest = URLSessionLogger.processAndLogRequest(request,
                                                                        sessionTaskId: taskId,
                                                                        instrumentation: self,
                                                                        shouldInjectHeaders: shouldInject)
        
        // Try to inject headers using industry-standard approach (private setCurrentRequest: selector)
        if shouldInject, let instrumentedRequest = instrumentedRequest {
          injectHeadersIntoTask(task, request: instrumentedRequest)
        }
        
        // Store request for tracking — only when not already stored by the factory path.
        // The factory path (bridgedArgumentForFactory) stores the instrumented request
        // (with traceparent in allHTTPHeaderFields); the resume path falls back here only
        // for tasks that were not created through the factory swizzle (e.g. async/await).
        // Store instrumentedRequest when available so traceparent is captured in reqHeaders.
        // ifAbsent: true makes the check-and-set atomic inside the barrier, preventing a race
        // where the resume path overwrites a factory-stored instrumented request (with traceparent).
        storeRequest(instrumentedRequest ?? request, forTaskId: taskId, ifAbsent: true)

        // Handle iOS 15+ async/await - detect and set up delegate for completion tracking
        if #available(macOS 12.0, iOS 15.0, tvOS 15.0, watchOS 8.0, *) {
          // Try to detect if this is an async/await call
          var isAsyncContext = false
          
          if #available(OSX 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *) {
            // iOS 16+: Use Task.basePriority as reliable indicator
            isAsyncContext = Task.basePriority != nil
          } else {
            // iOS 15: Heuristic - async tasks typically have no delegate
            // Note: task.delegate is only available on iOS 15+
            if #available(macOS 12.0, iOS 15.0, tvOS 15.0, watchOS 8.0, *) {
              let hasDelegate = task.delegate != nil
              let isRunning = task.state == .running
              let hasSessionDelegate = (task.value(forKey: "session") as? URLSession)?.delegate != nil
              isAsyncContext = !hasDelegate && !isRunning && !hasSessionDelegate
            }
          }
          
          if isAsyncContext {
            #if DEBUG
            Log.testLog("[URLSessionInstrumentation] ✅ Detected async/await context, tracking request")
            #endif
            
            // Track this task with its ID
            self.setIdKey(value: taskId, for: task)

            // Set fake delegate if needed to capture completion
            // Note: task.delegate is iOS 15+ (already guaranteed by outer #available)
            if task.delegate == nil, task.state != .running, (task.value(forKey: "session") as? URLSession)?.delegate == nil {
              let fakeDelegate = FakeDelegate()
              fakeDelegate.instrumentation = self
              task.delegate = fakeDelegate
            }
          }
        }
      }
    }
    
    /// Injects headers into a URLSessionTask using industry-standard approach
    /// 
    /// This method attempts to modify the task's currentRequest by:
    /// 1. Checking if currentRequest is already mutable (rare but possible)
    /// 2. Using the private `setCurrentRequest:` selector if available (most task types support this)
    /// 3. Gracefully degrading if neither approach works
    ///
    /// This is based on the industry-standard implementation used by major APM vendors:
    /// - Use `setCurrentRequest:` with `respondsToSelector:` safety check
    /// - Call it dynamically using `methodForSelector`
    /// - Accept silent failure if the method isn't available
    ///
    /// - Parameters:
    ///   - task: The URLSessionTask to modify
    ///   - request: The instrumented request with headers to inject
    private func injectHeadersIntoTask(_ task: URLSessionTask, request: URLRequest) {
        // Always use setCurrentRequest: to inject headers.
        // task.currentRequest returns a copy — mutating NSMutableURLRequest in-place has no effect
        // on what the task actually sends. setCurrentRequest: is the only way to push the change back.
        let setCurrentRequestSelector = NSSelectorFromString("setCurrentRequest:")
        guard task.responds(to: setCurrentRequestSelector) else {
            // Task doesn't support setCurrentRequest: - headers won't be injected
            // This is acceptable - some task types may not support header injection
            Log.d("[URLSessionInstrumentation] Task \(type(of: task)) doesn't respond to setCurrentRequest:, skipping header injection")
            return
        }
        
        // Create mutable copy with headers from instrumented request
        guard let currentRequest = task.currentRequest else {
            Log.d("[URLSessionInstrumentation] No currentRequest available")
            return
        }
        
        guard let newRequest = (currentRequest as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            Log.d("[URLSessionInstrumentation] Failed to create mutable copy of currentRequest")
            return
        }
        
        // Copy headers from instrumented request
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            newRequest.setValue(value, forHTTPHeaderField: key)
        }
        
        // Call setCurrentRequest: dynamically (industry-standard pattern)
        let setterIMP = task.method(for: setCurrentRequestSelector)
        typealias SetterFunc = @convention(c) (Any, Selector, URLRequest) -> Void
        let setter = unsafeBitCast(setterIMP, to: SetterFunc.self)
        setter(task, setCurrentRequestSelector, newRequest as URLRequest)
        
        #if DEBUG
        Log.d("[URLSessionInstrumentation] ✅ Successfully injected headers into \(type(of: task)) using setCurrentRequest:")
        #endif
    }

    // Helpers
    private func idKeyForTask(_ task: URLSessionTask) -> String {
        var id = objc_getAssociatedObject(task, &idKey) as? String
        if id == nil {
            id = UUID().uuidString
            objc_setAssociatedObject(task, &idKey, id, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        return id!
    }
    
    internal func setIdKey(value: String, for task: URLSessionTask) {
        objc_setAssociatedObject(task, &idKey, value, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    
    private func createRequestState(for id: String) {
        var state = requestMap[id]
        if requestMap[id] == nil {
            state = NetworkRequestState()
            requestMap[id] = state
        }
    }
}

class FakeDelegate: NSObject, URLSessionTaskDelegate {
    weak var instrumentation: URLSessionInstrumentation?
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Intentionally empty - we only care about metrics collection
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        #if DEBUG
        Log.testLog("[FakeDelegate] didFinishCollecting called, forwarding to instrumentation")
        #endif
        instrumentation?.urlSession(session, task: task, didFinishCollecting: metrics)
    }
}

@available(macOS 12.0, iOS 15.0, tvOS 15.0, watchOS 8.0, *)
class AsyncTaskDelegate: NSObject, URLSessionTaskDelegate {
    private weak var instrumentation: URLSessionInstrumentation?
    private let sessionTaskId: String
    
    init(instrumentation: URLSessionInstrumentation, sessionTaskId: String) {
        self.instrumentation = instrumentation
        self.sessionTaskId = sessionTaskId
        super.init()
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let instrumentation = instrumentation else {
            return
        }
        
        // Call the instrumentation's method to handle the completion
        // This ensures we go through the same logging path as other requests
        instrumentation.urlSession(session, task: task, didCompleteWithError: error)
    }
}
