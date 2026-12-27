import Foundation

#if canImport(UIKit)
import UIKit
#endif

extension Notification.Name {
    static let cxRumNotification = Notification.Name("cxRumNotification")
    static let cxRumNotificationUserActions = Notification.Name("cxRumNotificationUserActions")
}

public class CoralogixRum {
    internal var coralogixExporter: CoralogixExporter?
    /// The SDK's own tracer provider, kept so `flush()` can force-export without
    /// reaching through the global `OpenTelemetry.instance` (which another OTel
    /// consumer in the host app may have re-registered).
    internal var tracerProviderSdk: TracerProviderSdk?
    /// The SDK's copies of crash reports and their delivery records.
    internal lazy var crashDeliveryStore = CrashDeliveryStore()
    /// Background time for work that has to finish after the app leaves the foreground.
    internal lazy var backgroundTasks: BackgroundTaskRunning = ApplicationBackgroundTaskRunner()
    /// Keeps the marker of a hang the watchdog reports, for the next launch to find if this one ends during it.
    internal lazy var fatalHangWatch = FatalHangWatch(store: self.crashDeliveryStore) { [weak self] in
        self?.liveCrashSession
    }
    /// This process as its crash report will name it; nil when the system would not say. A
    /// variable so a test can stand for an earlier process.
    internal var ownProcess: ProcessIdentity? = ProcessIdentity.current
    /// Sends the crashes earlier launches left behind; started by `completeCrashRecovery`.
    internal lazy var crashDeliveryScheduler = CrashDeliveryScheduler(
        store: self.crashDeliveryStore,
        sender: self,
        backgroundTasks: self.backgroundTasks,
        isOnline: { [weak self] in self?.coralogixExporter?.reachability?.isOnline ?? true })
    /// The crashes `recoverPendingCrashes` lined up, newest first, for `completeCrashRecovery`.
    internal var pendingRecoveredCrashes: [CrashDeliveryScheduler.Item] = []
    /// Guards `pendingRecoveredCrashes`: written during init and read-and-cleared after it.
    internal let crashRecoveryLock = NSLock()
    internal var networkManager = NetworkManager()
    internal var viewManager = ViewManager(keyChain: KeychainManager())
    internal var sessionManager: SessionManager?
    internal var timeMeasurementTracker: TimeMeasurementTracker?
    internal var sessionInstrumentation: URLSessionInstrumentation?
    internal var metricsManager = MetricsManager()
    internal let readinessGroup = DispatchGroup()
    internal var isNetworkInstrumentationReady = false
    private let notificationCenter = NotificationCenter.default

    /// Closures from `CoralogixExporterOptions` cached once at
    /// `initializeUserActionsInstrumentation()` to avoid copying the options
    /// struct on every tap event. The struct gives `let` semantics to each
    /// closure even though the container itself must be `var` (set post-init).
    internal struct UserActionsDelegates {
        let shouldSendText: ((UIView, String) -> Bool)?
        let resolveTargetName: ((UIView) -> String?)?
    }
    internal var userActionsDelegates: UserActionsDelegates?

    internal lazy var tracerProvider: () -> Tracer = {
        return OpenTelemetry.instance.tracerProvider.get(
            instrumentationName: Keys.iosSdk.rawValue,
            instrumentationVersion: Global.sdk.rawValue
        )
    }
    
    static var isInitialized = false
    /// Set when this init was ignored because another instance was live. Its calls go to the live SDK.
    private var isInert = false
    /// An init is between its claim and the end of startup. Guarded by `liveInstanceLock`.
    private static var initClaimed = false
    static var mobileSDK: MobileSDK = MobileSDK()

    /// The most recently initialized instance, the only one that publishes to the RUM bus. Held strongly:
    /// RUM keeps itself alive until `shutdown()`, whether or not the app keeps the object.
    internal static var liveInstance: CoralogixRum?
    internal static let liveInstanceLock = NSLock()

    /// The live SDK an ignored init's handle acts on, as Android's singleton handle does; nil for any other instance.
    private var forwardee: CoralogixRum? {
        guard isInert else { return nil }
        Self.liveInstanceLock.lock()
        defer { Self.liveInstanceLock.unlock() }
        return Self.liveInstance
    }
    /// Serialises init and shutdown like Android's synchronized initialize/shutdown; recursive so a re-entrant call cannot deadlock.
    private static let lifecycleLock = NSRecursiveLock()

    /// CX-35956: `getCustomTracer()` may succeed only once per SDK lifecycle (`shutdown()` clears).
    private static var customTracerIssued = false
    /// Serializes check-and-set for `customTracerIssued` so concurrent `getCustomTracer()` calls cannot both succeed.
    private static let customTracerIssuanceLock = NSLock()

    /// Instrumentations already installed for this SDK lifecycle. Guards the top-up that runs when a
    /// session rotates into being sampled in: none of the `initialize*Instrumentation()` functions are
    /// idempotent — they register observers, start monitors and install swizzles — so each type must be
    /// installed at most once however many rotations occur.
    private let installedInstrumentationsLock = NSLock()
    private var installedInstrumentations: Set<CoralogixExporterOptions.InstrumentationType> = []

    /// Whether the SDK's `init` may be sent. Every session gets its own (see `emitInitSpanOnRotation`):
    /// `pending` until startup has a tracer to send it with, `active` from then on, and `retired` once
    /// `shutdown()` has run, so a rotation callback already in flight can't send one.
    internal enum InitSpanState { case pending, active, retired }
    internal let initSpanLock = NSLock()
    internal var initSpanState: InitSpanState = .pending
    /// The session the last `init` was sent for, so a session never reports two.
    internal var lastInitSessionId: String?

    /// Resets CX-35956 singleton state when tests reinitialize the SDK in-process without calling `shutdown()`.
    internal static func resetCustomTracerIssuanceForTesting() {
        customTracerIssuanceLock.lock()
        defer { customTracerIssuanceLock.unlock() }
        customTracerIssued = false
    }
    
    public init(
        options: CoralogixExporterOptions,
        sdkFramework: SdkFramework = .swift,
        sessionManager: @autoclosure () -> SessionManager? = SessionManager.forLaunch()
    ){
        CoralogixRum.lifecycleLock.lock(); defer { CoralogixRum.lifecycleLock.unlock() }
        // One SDK per process: check-and-claim in one hold so racing inits cannot both start.
        CoralogixRum.liveInstanceLock.lock()
        let busy = CoralogixRum.initClaimed || (CoralogixRum.isInitialized && CoralogixRum.liveInstance != nil)
        if !busy { CoralogixRum.initClaimed = true }
        CoralogixRum.liveInstanceLock.unlock()
        guard !busy else {
            self.isInert = true
            Log.w("CoralogixRum is already initialized!")
            return
        }
        // Released after attachBus has set liveInstance, or on any early startup return.
        defer {
            CoralogixRum.liveInstanceLock.lock()
            CoralogixRum.initClaimed = false
            CoralogixRum.liveInstanceLock.unlock()
        }
        CoralogixRum.mobileSDK = MobileSDK(sdkFramework: sdkFramework)
        Log.isDebug = options.debug
        self.sessionManager = sessionManager()
        self.displayCoralogixWord()
        
        // Startup is unconditional, including for a sampled-out session. Network instrumentation
        // has to stay installed so outgoing requests still carry trace context — a session that
        // never initialized emits no `traceparent` at all, which breaks backend correlation for
        // the whole sampled-out population. What must not be reported is dropped per span at
        // export instead; which instrumentations are installed at all is resolved by
        // `initializeEnabledInstrumentations`.
        let initialSampledIn = options.sdkSampler.shouldInitialized()
        self.startup(options: options, initialSampledIn: initialSampledIn)
    }
    
    deinit {
        self.removeNotification()
    }
    
    private func removeNotification() {
        NotificationCenter.default.removeObserver(self, name: .cxRumNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: .cxRumNotificationUserActions, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didFinishLaunchingNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.willTerminateNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }
    
    private func startup(options: CoralogixExporterOptions, initialSampledIn: Bool) {
        guard let sessionManager = self.sessionManager else {
            Log.e("SessionManager is nil.")
            return
        }
        Log.isDebug = options.debug

        self.setupCoreModules()
        self.setupExporter(sessionManager: sessionManager, options: options)
        self.timeMeasurementTracker = TimeMeasurementTracker(sessionManager: sessionManager)

        // Seed the exporter and install the reroll hooks immediately after the exporter
        // exists, before swizzling or instrumentation init can drive a session rotation
        // (e.g. a tap or foreground notification arriving mid-startup). Re-rolling on every
        // rotation gives long-running apps a fresh probability per session.
        //
        // SessionManager owns the roll: it happens inside the rotation lock so the decision
        // is atomic with the session identity and gets stamped on every span
        // (is_session_sampled_in). The callback receives that rotation's own decision as an
        // argument — rolling again here would let the filter and the stamp disagree, and
        // re-reading the live flag would let a concurrent rotation hide a sampled-in transition
        // from the callback meant to act on it.
        sessionManager.attachCrashStampObserverIfNeeded(CrashContextSession.write)
        // Before the decision is seeded, so the first session's mode is derived with it.
        sessionManager.setErrorOnlyPolicy { options.sessionMode(sampledIn: $0) == .errorOnly }
        sessionManager.setSessionSampledIn(initialSampledIn)
        // The first record of this launch: written at adoption, whatever the sampling decision,
        // so a crash in a sampled-out session that still reports errors finds its session.
        self.coralogixExporter?.recordLiveSession()
        sessionManager.samplingRoller = { options.sdkSampler.shouldInitialized() }
        self.coralogixExporter?.updateSessionSampling(sampledIn: initialSampledIn)
        sessionManager.samplingReevaluationCallback = { [weak self] _, sampledIn in
            guard let self else { return }
            self.coralogixExporter?.updateSessionSampling(sampledIn: sampledIn)
            self.emitInitSpanOnRotation()

            // Eligibility is re-resolved, not just reported. A session that rolled sampled-out
            // installed almost nothing; when a rotation rolls it sampled-in those instrumentations
            // become eligible and have to be installed now, or the session would report only what
            // survives without them for the rest of the process. Eligibility only ever widens —
            // a rotation to sampled-out cannot uninstall swizzles — so this only ever adds.
            //
            // Fires outside `sessionLock` (see `SessionManager.fireRotationCallbacks`), on whichever
            // thread rotated — so the install itself is hopped to main rather than run there. See
            // `topUpInstrumentations`.
            self.topUpInstrumentations(using: options, sampledIn: options.sessionMode(sampledIn: sampledIn).reports)
        }

        self.setupTracer(applicationName: options.application)
        self.swizzle()
        // Whatever the options: the copies made at image load are cleaned up even when nothing is sent.
        self.recoverPendingCrashes()
        // A session held until an error installs everything a sampled-in one does, crash capture included.
        self.installEligibleInstrumentations(using: options,
                                             sampledIn: options.sessionMode(sampledIn: initialSampledIn).reports)
        self.emitStartupInitSpan()

        CoralogixRum.isInitialized = true
        self.attachBus(to: sessionManager)

        // Must run after isInitialized flips: SpanUploader rejects uploads and
        // flush() no-ops before that, so crash recovery could never be confirmed.
        self.completeCrashRecovery()
    }
    
    /// Installs whatever a rotation has made newly eligible, on the main thread.
    ///
    /// The reevaluation callback fires on whichever thread rotated the session — often a touch
    /// handler or a span-emission path — but the initializers are written for the main thread:
    /// `MetricsManager.eventReporter` is documented as set-once-on-main with unsynchronized reads
    /// from the MetricKit and ANR callbacks, the frame detector drives the main run loop, and the
    /// network initializer blocks for up to half a second waiting on swizzling readiness when it is
    /// called off-main. Hopping mirrors `reportHybridUserInteraction`: main-thread callers stay
    /// synchronous, everyone else is deferred rather than blocking the rotating thread.
    private func topUpInstrumentations(using options: CoralogixExporterOptions, sampledIn: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                // The rotation that queued this can be followed by `shutdown()` before it runs, and
                // reinstalling then would undo the teardown. A rotation that happens *after* shutdown
                // never reaches here at all, because shutdown clears the callback.
                guard let self, self.isInitialized else { return }
                self.topUpInstrumentations(using: options, sampledIn: sampledIn)
            }
            return
        }

        self.installEligibleInstrumentations(using: options, sampledIn: sampledIn)
    }

    /// Installs every instrumentation that is eligible now and not already installed.
    ///
    /// Safe to call repeatedly: `claimInstallation(of:)` hands out each type exactly once, which is
    /// what makes the rotation top-up possible at all — the initializers register observers and
    /// install swizzles, so calling one twice would double every event it produces.
    private func installEligibleInstrumentations(using options: CoralogixExporterOptions,
                                                 sampledIn: Bool) {
        let instrumentationMap: [(CoralogixExporterOptions.InstrumentationType, () -> Void)] = [
            (.lifeCycle, self.initializeLifeCycleInstrumentation),
            (.userActions, self.initializeUserActionsInstrumentation),
            (.network, self.initializeNetworkInstrumentation),
            (.errors, self.initializeCrashInstrumentation),
            (.mobileVitals, self.initializeMobileVitalsInstrumentation),
            (.anr, self.initializeANRInstrumentation)
        ]
        
        for (type, initializer) in instrumentationMap
        where Self.shouldInstall(type, options: options, sampledIn: sampledIn) {
            guard self.claimInstallation(of: type) else { continue }
            initializer()
        }
    }

    /// Whether `type` has been installed for this SDK lifecycle.
    internal func isInstrumentationInstalled(_ type: CoralogixExporterOptions.InstrumentationType) -> Bool {
        self.installedInstrumentationsLock.lock()
        defer { self.installedInstrumentationsLock.unlock() }
        return self.installedInstrumentations.contains(type)
    }

    /// Returns `true` to exactly one caller per instrumentation type, for the SDK's lifecycle.
    private func claimInstallation(of type: CoralogixExporterOptions.InstrumentationType) -> Bool {
        self.installedInstrumentationsLock.lock()
        defer { self.installedInstrumentationsLock.unlock() }
        return self.installedInstrumentations.insert(type).inserted
    }

    /// Whether crashes left behind by earlier launches are recovered at init. Follows only the
    /// `.errors` switch, never this launch's sampling roll — see `recoverPendingCrashes`.
    internal static func shouldRecoverCrashes(options: CoralogixExporterOptions) -> Bool {
        options.shouldInitInstrumentation(instrumentation: .errors)
    }

    /// Resolves whether `type` is installed for this session.
    ///
    /// Most instrumentations follow the plain rule on `CoralogixExporterOptions`. Two cannot, because
    /// they are installed for reasons the caller's on/off switch does not describe:
    ///
    /// - `.userActions` also feeds touches to hybrid wrappers, so the touch swizzles go in regardless
    ///   of the option and of sampling. Whether a tap becomes a span is decided separately by
    ///   `Helper.shouldEmitUserActionSpan` and the exporter's sampling filter.
    /// - `.network` also injects the `traceparent` header, so it goes in when either the events will
    ///   be reported or propagation is on.
    ///
    /// Internal so the decision can be asserted directly in tests — observing installed swizzles is
    /// global process state and makes for far weaker assertions.
    internal static func shouldInstall(_ type: CoralogixExporterOptions.InstrumentationType,
                                       options: CoralogixExporterOptions,
                                       sampledIn: Bool) -> Bool {
        switch type {
        case .userActions:
            return Helper.shouldInstallTouchSwizzles(options: options,
                                                     sdkFramework: CoralogixRum.mobileSDK.sdkFramework)
        case .network:
            return Helper.shouldInstallNetworkInstrumentation(options: options, sampledIn: sampledIn)
        default:
            return options.shouldInstallInstrumentation(type, sampledIn: sampledIn)
        }
    }
    
    // MARK: - Tracing
    internal func setupTracer(applicationName: String) {
        guard let exporter = self.coralogixExporter else {
            Log.e("Failed to setup tracer: coralogixExporter is nil")
            return
        }
        
        // Merge with the default Resource so the OTel SDK fields
        // (telemetry.sdk.name, telemetry.sdk.language, telemetry.sdk.version)
        // are preserved alongside service.name.
        let resource = Resource().merging(other: Resource(attributes: [
            ResourceAttributes.serviceName.rawValue: .string(applicationName)
        ]))
        
        let spanProcessor = BatchSpanProcessor(
            spanExporter: exporter,
            scheduleDelay: Double(Global.BatchSpan.scheduleDelay.rawValue),
            maxExportBatchSize: Global.BatchSpan.maxExportBatchSize.rawValue,
            scheduledExportCallback: { [weak self] in self?.publishToBus(.flushing(fatal: false)) }
        )
        
        // Installed directly, not wrapped in `parentBased`: a parent-based sampler would inherit the
        // parent's decision and so could never clear the flag on a network span whose parent is a
        // sampled global custom span, which is exactly the case the flags byte has to report.
        let sampler = CxCustomSampler(excludeFromSampling: exporter.getOptions().excludeFromSampling)

        let tracerProvider = TracerProviderBuilder()
            .with(resource: resource)
            .with(sampler: sampler)
            .add(spanProcessor: spanProcessor)
            .build()

        self.tracerProviderSdk = tracerProvider
        OpenTelemetry.registerTracerProvider(tracerProvider: tracerProvider)
    }
    
    private func setupExporter(sessionManager: SessionManager, options: CoralogixExporterOptions) {
        self.viewManager.applyUrlMasking(options.urlMasking)
        let exporter = CoralogixExporter(
            options: options,
            sessionManager: sessionManager,
            networkManager: self.networkManager,
            viewManager: self.viewManager,
            metricsManager: self.metricsManager
        )
        exporter.reachability = self.networkManager
        self.coralogixExporter = exporter
    }
    
    private func setupCoreModules() {
        self.initializeNavigationInstrumentation()
        // Tracking the app's state and the pre-suspension flush are not telemetry, so they do not
        // follow the sampling roll — see initializeAppStateObservers.
        self.initializeAppStateObservers()
        // CX-40573: Mobile-vitals payloads now flow through the typed
        // MetricsCollector protocol instead of the previous closure on
        // MetricsManager. Wire format is unchanged — pinned by
        // WireFormatTests.testMetricsManager_protocolPath_equalsClosurePath_endToEnd.
        self.metricsManager.metricsCollector = SpanMetricsCollector { [weak self] in
            self?.makeSpan(event: .mobileVitals, source: nil, severity: .info)
        }
    }
    
    private func swizzle() {
        // Navigation swizzles are always active — they track view lifecycle
        // independently of the userActions instrumentation setting.
        UIViewController.swizzleViewDidAppear
        UIViewController.swizzleViewDidDisappear
        // Touch-event swizzles are installed on demand inside
        // initializeUserActionsInstrumentation() so they are never active
        // when userActions instrumentation is disabled.
    }
    
    // MARK: - Public API
    
    public var labels: [String: Any]? {
        if let live = forwardee { return live.labels }
        guard self.isInitialized else { return nil }
        return self.options?.labels
    }
    
    public var userContext: UserContext? {
        if let live = forwardee { return live.userContext }
        guard self.isInitialized else { return nil }
        return self.options?.userContext
    }


    /// Updates the user context associated with all subsequent telemetry events.
    ///
    /// Use this to attach or replace identifying information about the current user
    /// (such as user ID, name, or email). Passing `nil` clears the existing user context.
    ///
    /// Notes:
    /// - This call has no effect if the SDK has not been initialized.
    /// - The provided `UserContext` is propagated to the underlying exporter and will
    ///   be applied to future events only; previously sent data is not modified.
    /// - The next exported event is promoted to a snapshot event so the backend
    ///   refreshes its session-level user info immediately.
    ///
    /// - Parameter userContext: The new user context to associate with telemetry, or `nil` to clear it.
    public func setUserContext(userContext: UserContext?) {
        if let live = forwardee { return live.setUserContext(userContext: userContext) }
        guard self.isInitialized else { return }
        // Store the context before arming the snapshot trigger: if a span races in
        // between, the worst case is one non-snapshot event with the new user data —
        // the reverse order could promote a snapshot still carrying the old user.
        self.coralogixExporter?.update(userContext: userContext)
        // The token captures the context it was armed for: the promoted event's own
        // identity sources (span attributes stamped at creation, options copied per
        // span at encode) can predate this call, and the snapshot must reflect
        // exactly the context that requested it — including a clear, which the
        // token records as nil.
        self.coralogixExporter?.getSessionManager().triggerSnapshotOnNextEvent(userContext: userContext)
    }
    
    public func set(labels: [String: Any]) {
        if let live = forwardee { return live.set(labels: labels) }
        guard self.isInitialized else { return }
        self.coralogixExporter?.update(labels: labels)
    }
    
    public func reportError(exception: NSException,
                            data: [String: Any]? = nil,
                            labels: [String: Any]? = nil) {
        if let live = forwardee { return live.reportError(exception: exception, data: data, labels: labels) }
        guard self.isInitialized else { return }
        self.reportErrorWith(exception: exception, data: data, labels: labels)
    }

    public func reportError(error: NSError,
                            data: [String: Any]? = nil,
                            labels: [String: Any]? = nil) {
        if let live = forwardee { return live.reportError(error: error, data: data, labels: labels) }
        guard self.isInitialized else { return }
        self.reportErrorWith(error: error, data: data, labels: labels)
    }

    public func reportError(error: Error,
                            data: [String: Any]? = nil,
                            labels: [String: Any]? = nil) {
        if let live = forwardee { return live.reportError(error: error, data: data, labels: labels) }
        guard self.isInitialized else { return }
        self.reportErrorWith(error: error, data: data, labels: labels)
    }

    public func reportError(message: String, data: [String: Any]? = nil, labels: [String: Any]? = nil) {
        if let live = forwardee { return live.reportError(message: message, data: data, labels: labels) }
        guard self.isInitialized else { return }
        self.reportErrorWith(message: message, data: data, labels: labels)
    }
    
    public func reportError(message: String,
                            stackTrace: [[String: Any]],
                            errorType: String?,
                            isCrash: Bool = false,
                            arch: String? = nil,
                            buildId: String? = nil,
                            stackTraceType: String? = nil,
                            customAttributes: [String: Any]? = nil,
                            labels: [String: Any]? = nil,
                            source: String? = nil) {
        if let live = forwardee {
            return live.reportError(message: message, stackTrace: stackTrace, errorType: errorType, isCrash: isCrash,
                                    arch: arch, buildId: buildId, stackTraceType: stackTraceType,
                                    customAttributes: customAttributes, labels: labels, source: source)
        }
        guard self.isInitialized else { return }
        self.reportErrorWith(message: message,
                             stackTrace: stackTrace,
                             errorType: errorType,
                             isCrash: isCrash,
                             arch: arch,
                             buildId: buildId,
                             stackTraceType: stackTraceType,
                             customAttributes: customAttributes,
                             labels: labels,
                             source: source)
    }

    /// Reports a Dart obfuscated error from Flutter.
    ///
    /// Use when the Dart stack trace is not symbolicated — pass raw virtual addresses
    /// extracted from the obfuscated crash output.
    ///
    /// - Parameters:
    ///   - message: The error message.
    ///   - obfuscatedStackTrace: Array of virtual address strings (e.g. `["0x00000000003da15f", ...]`).
    ///   - arch: The CPU architecture (e.g. `"arm64"`).
    ///   - buildId: The Dart snapshot build ID used for symbolication.
    ///   - stackTraceType: The stack trace type (e.g. `"obfuscated"`).
    ///   - customAttributes: Optional custom attributes to attach to the error event.
    ///   - isCrash: Whether the error terminated the app.
    ///   - source: How the wrapper caught the error, for `event_context.source`. `nil` reports
    ///     it as `captured`.
    public func reportError(message: String,
                            obfuscatedStackTrace: [String],
                            arch: String? = nil,
                            buildId: String? = nil,
                            stackTraceType: String? = Keys.obfuscated.rawValue,
                            customAttributes: [String: Any]? = nil,
                            labels: [String: Any]? = nil,
                            isCrash: Bool = false,
                            source: String? = nil) {
        if let live = forwardee {
            return live.reportError(message: message, obfuscatedStackTrace: obfuscatedStackTrace, arch: arch,
                                    buildId: buildId, stackTraceType: stackTraceType,
                                    customAttributes: customAttributes, labels: labels, isCrash: isCrash, source: source)
        }
        guard self.isInitialized else { return }
        self.reportErrorWith(message: message,
                             obfuscatedStackTrace: obfuscatedStackTrace,
                             arch: arch,
                             buildId: buildId,
                             stackTraceType: stackTraceType,
                             customAttributes: customAttributes,
                             labels: labels,
                             isCrash: isCrash,
                             source: source)
    }
    
    public func reportMobileVitalsMeasurement(type: String, metrics: [HybridMetric]) {
        if let live = forwardee { return live.reportMobileVitalsMeasurement(type: type, metrics: metrics) }
        guard self.isInitialized else { return }
        if (CoralogixRum.mobileSDK.sdkFramework.isNative) { return }

        var vitalArray = [[String: Any]]()
        metrics.forEach { element in
            let vital = [
                element.name: [
                    Keys.mobileVitalsUnits.rawValue: element.units,
                    Keys.value.rawValue: element.value
                ]
            ]
            vitalArray.append(vital)
        }
        // CX-40573: same wire format as before, routed through the typed
        // MetricsCollector path so the orchestrator owns span creation.
        guard let collector = self.metricsManager.metricsCollector else {
            Log.d("[CoralogixRum] metricsCollector not wired; dropping hybrid measurement type=\(type) metrics=\(metrics.count)")
            return
        }
        collector.collect([VitalsMetric(name: type, payload: vitalArray)])
    }

    public func reportMobileVitalsMeasurement(type: String, value: Double, units: String) {
        if let live = forwardee { return live.reportMobileVitalsMeasurement(type: type, value: value, units: units) }
        guard self.isInitialized else { return }
        if (CoralogixRum.mobileSDK.sdkFramework.isNative) { return }

        let payload: [String: Any] = [
            Keys.mobileVitalsUnits.rawValue: units,
            Keys.value.rawValue: value
        ]
        guard let collector = self.metricsManager.metricsCollector else {
            Log.d("[CoralogixRum] metricsCollector not wired; dropping hybrid measurement type=\(type) value=\(value)")
            return
        }
        collector.collect([VitalsMetric(name: type, payload: payload)])
    }
    
    public func setView(name: String) {
        if let live = forwardee { return live.setView(name: name) }
        guard self.isInitialized else { return }
        let cxView = CXView(state: .notifyOnAppear, name: name)
        self.trackNavigation(for: cxView)
    }
    
    public func log(severity: CoralogixLogSeverity,
                    message: String,
                    data: [String: Any]? = nil,
                    labels: [String: Any]? = nil) {
        if let live = forwardee { return live.log(severity: severity, message: message, data: data, labels: labels) }
        guard self.isInitialized else { return }
        self.logWith(severity: severity, message: message, data: data, labels: labels)
    }
    
    /// Forces immediate export of every span still queued in the batch processor,
    /// which otherwise holds spans for up to `Global.BatchSpan.scheduleDelay` seconds.
    /// Uploads happen synchronously on a background queue; `completion` fires once the
    /// flush attempt (successful or not) finishes. Called automatically when a crash
    /// is reported; hybrid bridges call it before a fatal error terminates the process.
    public func flush(completion: (() -> Void)? = nil) {
        if let live = forwardee { return live.flush(completion: completion) }
        self.flushSpans(completion: completion)
    }

    /// Every RUM flush (the app's, background, crash) tells replay to flush too.
    internal func flushSpans(completion: (() -> Void)? = nil) {
        self.flushSpans(announcing: .flushing(fatal: false), completion: completion)
    }

    /// The flush of a live hybrid crash report: the process may die right after, so replay is told it is fatal.
    internal func flushCrashSpans() {
        self.flushSpans(announcing: .flushing(fatal: true), completion: nil)
    }

    private func flushSpans(announcing message: RumToReplay, completion: (() -> Void)?) {
        self.publishToBus(message)
        guard self.isInitialized, let tracerProviderSdk = self.tracerProviderSdk else {
            completion?()
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            tracerProviderSdk.forceFlush(timeout: TimeInterval(Global.BatchSpan.forceFlushTimeout.rawValue))
            completion?()
        }
    }

    /// How long `shutdown()` waits for the batch processor to stop, as Android bounds its own.
    static let tracerProviderShutdownTimeout: TimeInterval = 5

    /// Drains and stops the batch processor while uploads are gated off. Left running, it exports
    /// what it still holds once a later init reopens the gate — a stored crash then goes out from
    /// here and again from the new instance's own pass. Stopping waits for an export already on the
    /// network, so it runs off the calling thread and is waited for at most
    /// `tracerProviderShutdownTimeout`. The reference is kept: `flush()` reads it from any thread,
    /// and a stopped provider ignores it.
    private func stopTracerProvider() {
        guard let provider = self.tracerProviderSdk else { return }
        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            provider.shutdown()
            stopped.signal()
        }
        if stopped.wait(timeout: .now() + Self.tracerProviderShutdownTimeout) == .timedOut {
            Log.w("[CoralogixRum] the batch processor is still stopping; shutdown is not waiting for it")
        }
    }

    /// Shutdown runs once per instance: a repeat returns at once instead of waiting again on the
    /// batch processor.
    private let shutdownLock = NSLock()
    private var hasShutDown = false

    private var isShutDown: Bool {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        return hasShutDown
    }

    public func shutdown() {
        if isInert { forwardee?.shutdown(); return }
        guard self.tearDown() else { return }
        // Outside the lifecycle lock: an init on another thread, main included, must not wait out this bound.
        stopTracerProvider()
    }

    /// Everything shutdown does but wait for pending sends, serialised with init. false when already shut down.
    private func tearDown() -> Bool {
        CoralogixRum.lifecycleLock.lock(); defer { CoralogixRum.lifecycleLock.unlock() }
        shutdownLock.lock()
        let alreadyShutDown = hasShutDown
        hasShutDown = true
        shutdownLock.unlock()
        guard !alreadyShutDown else { return false }
        self.shutDownBus()
        // Before the batch processor is stopped: a stop that outlasts its bound, or a later init
        // reopening the process-wide gate, must not let this instance's exporter send anything.
        self.coralogixExporter?.retire()
        CoralogixCustomGlobalSpanRegistry.shared.teardownIfNeeded()
        Self.customTracerIssuanceLock.lock()
        CoralogixRum.customTracerIssued = false
        CoralogixRum.isInitialized = false
        Self.customTracerIssuanceLock.unlock()
        self.initSpanLock.lock()
        self.initSpanState = .retired
        self.initSpanLock.unlock()
        self.crashDeliveryScheduler.stop()
        self.removeNotification()
        self.metricsManager.removeObservers()
        self.timeMeasurementTracker?.teardown()
        self.timeMeasurementTracker = nil

        // SessionManager keeps its own foreground and interaction observers, and shutdown does not
        // tear it down, so sessions keep rotating after the host has stopped the SDK. Leaving the
        // reevaluation callback installed would let one of those rotations reinstall everything this
        // method just removed — MetricKit, the detector timers, the lifecycle observers, the ANR
        // watchdog and the crash handler — with nothing to stop them again and nothing exported to
        // make it visible. Re-arming a crash handler after an explicit shutdown is the case that
        // matters: shutdown is what a host calls when consent is withdrawn.
        self.sessionManager?.samplingReevaluationCallback = nil
        self.sessionManager?.detachCrashStampObserver()
        // Under the lock: it clears the saved session and view number, which a next SDK started
        // while the batch processor was still stopping would already have written.
        self.coralogixExporter?.shutdown(explicitTimeout: nil)
        return true
    }
    
    /// A shut-down instance stays off, even after another instance inits.
    public var isInitialized: Bool {
        if isInert { return forwardee?.isInitialized ?? false }
        return !isShutDown && CoralogixRum.isInitialized
    }
    
    public var getSessionId: String? {
        if let live = forwardee { return live.getSessionId }
        return self.sessionManager?.getSessionMetadata()?.sessionId
    }

    /// Ends the current RUM session and immediately starts a fresh one —
    /// e.g. on user logout — without a full `shutdown()` + `init()`. Behaves
    /// exactly like the automatic idle / max-age rotation: a new session ID is
    /// issued and the per-session state (error/click counters, snapshot
    /// throttle, view counter) resets. The current view is
    /// carried into the new session as view #0, so its events keep their view
    /// context automatically — no follow-up call needed.
    public func createNewSession() {
        if let live = forwardee { return live.createNewSession() }
        guard self.isInitialized else { return }
        self.sessionManager?.setupSessionMetadata()
    }
    
    public func setApplicationContext(application: String, version: String) {
        if let live = forwardee { return live.setApplicationContext(application: application, version: version) }
        guard self.isInitialized else { return }
        if self.coralogixExporter?.update(application: application, version: version) == true {
            self.publishConfigUpdateToBus()
        }
    }

    /// Reports a network request from a hybrid platform (Flutter / React Native).
    ///
    /// Call this from the hybrid bridge when the hybrid side completes an HTTP request.
    /// The dictionary should contain: `url`, `host`, `method`, `status_code`, `fragments`,
    /// `schema`, `http_response_body_size`; optional `status_text`, `custom_span_id`,
    /// `custom_trace_id`, `duration`, `traceparentSampled`, `traceparentSessionId`.
    ///
    /// `traceparentSampled` and `traceparentSessionId` are the `networkRequestSampling()` answer the
    /// wrapper took when the request started: the flag (`Bool`, or `"true"`/`"false"`) and the session it
    /// was for. Pass both for every request you report, whether or not a `traceparent` was sent. With them
    /// the event belongs to the session the request started in, as a native request's does, rather than the
    /// one live when it completed — so the event and the flag on the wire agree even if the session rotated
    /// while the request was in flight. `false` drops the event, and so does a session that is no longer
    /// known. Without them the event is reported in the session live at completion.
    ///
    /// `status_text` is the HTTP reason phrase (e.g. `"OK"`, `"Not Found"`) and is emitted as
    /// `network_request_context.status_text`. An `error_message` entry, if present, is
    /// accepted but not exported: the cross-platform wire schema keeps failure descriptions
    /// in `error_context` only, and no platform emits one in `network_request_context`.
    ///
    /// `duration` is the measured request duration in **milliseconds** (numeric value or
    /// numeric string, 0 up to 24 hours). When present, the exported event's
    /// `network_request_context.duration` reports this value and the underlying span is
    /// back-dated so its time range covers the actual request window. When absent, invalid,
    /// or out of range, the event is reported as a point in time at the moment of this call.
    /// Sub-millisecond durations are floored to 1 ms by the export pipeline, as for every
    /// other event type.
    public func setNetworkRequestContext(dictionary: [String: Any]) {
        if let live = forwardee { return live.setNetworkRequestContext(dictionary: dictionary) }
        guard self.isInitialized else { return }
        reportHybridNetworkRequest(dictionary)
    }

    /// Whether a network request starting now would be reported — the `traceparent` sampled flag a
    /// hybrid wrapper must send when it builds the header itself — with the session that decision is for
    /// and the app state the request starts in.
    ///
    /// Ask once per request, when it starts. The session can rotate at any time, so a cached answer goes
    /// stale. Pass the values back as `traceparentSampled`, `traceparentSessionId` and `isForeground` in
    /// `setNetworkRequestContext(dictionary:)`. One call rather than two so the flag and the session can
    /// never straddle a rotation.
    ///
    /// `isSampled` is `false` while network instrumentation is off, and before the SDK is initialized,
    /// when `sessionId` is `nil` as well: there is no session to decide for yet, so a wrapper should keep
    /// its own default until its initialization completes rather than treat that answer as a decision.
    /// Safe to call from any thread.
    public func networkRequestSampling() -> NetworkRequestSampling {
        if let live = forwardee { return live.networkRequestSampling() }
        // Reads the session the way a native network span does (`sessionSpanAttributes`), so a rotation
        // that is due happens first and the answer belongs to the session the request starts in.
        guard self.isInitialized,
              let options = self.options,
              let live = self.sessionManager?.liveSessionSampling() else {
            return NetworkRequestSampling(isSampled: false, sessionId: nil)
        }
        let isSampled = options.shouldInitInstrumentation(instrumentation: .network)
            && CxCustomSampler.exportsNetworkEvent(sampledIn: live.sampledIn || live.errorOnly,
                                                   excludeFromSampling: options.excludeFromSampling)
        return NetworkRequestSampling(isSampled: isSampled,
                                      sessionId: live.sessionId,
                                      isForeground: self.coralogixExporter?.getAppStateManager().isForeground)
    }

    /// Reports a user interaction event from a hybrid platform (Flutter / React Native).
    ///
    /// Call this from the hybrid bridge when the hybrid side detects an interaction event
    /// (tap, scroll, swipe). The native `userActions` instrumentation is automatically
    /// disabled when the SDK is initialised in hybrid mode, so this method is the only
    /// source of interaction spans in that configuration.
    ///
    /// The `dictionary` should contain the same keys that the native instrumentation
    /// produces internally:
    /// - `event_name`  (`String`) — `"click"` | `"scroll"` | `"swipe"`
    /// - `target_element` (`String`) — resolved element name
    /// - `element_classes` (`String`, optional) — UIKit class name
    /// - `element_id` (`String`, optional) — accessibility identifier
    /// - `target_element_inner_text` (`String`, optional) — visible label text
    /// - `scroll_direction` (`String`, optional) — `"up"` | `"down"` | `"left"` | `"right"`
    /// - `x` / `y` (`Double`, optional) — screen coordinates, in points (matching iOS mask
    ///   geometry — no unit conversion, unlike Android where the payload is dp)
    /// - `attributes` (`[String: Any]`, optional) — custom attributes
    /// - `is_masked` (`Bool`, optional) — authoritative masking verdict from a wrapper that
    ///   owns its own masking (Flutter). When present it overrides the SDK's own resolution
    ///   of the coordinates against the deliberate-masking geometry; the outcome is reported as
    ///   `interaction_context.is_masked_element` and drives inner-text redaction.
    ///
    /// May be called from any thread; off-main calls are processed asynchronously on the
    /// main thread, where masking is resolved.
    public func setUserInteraction(_ dictionary: [String: Any]) {
        if let live = forwardee { return live.setUserInteraction(dictionary) }
        guard self.isInitialized else { return }
        reportHybridUserInteraction(dictionary)
    }
    
    public func sendBeforeSendData(_ data: [[String: Any]]) {
        if let live = forwardee { return live.sendBeforeSendData(data) }
        guard self.isInitialized else { return }
        self.coralogixExporter?.sendBeforeSendData(data: data)
    }
    
    public func sendCustomMeasurement(name: String, value: Double) {
        if let live = forwardee { return live.sendCustomMeasurement(name: name, value: value) }
        guard self.isInitialized else { return }
        let span = self.makeSpan(event: .customMeasurement, source: nil, severity: .info)
        span.setAttribute(key: Keys.name.rawValue, value: name)
        span.setAttribute(key: Keys.value.rawValue, value: value)
        span.end()
    }

    // MARK: - Public custom time measurement API (CX-28920)

    /// Starts a named time measurement. The duration is reported via
    /// `endTimeMeasure(name:)` as a custom-measurement span (milliseconds).
    ///
    /// - Important: **You are responsible for calling `endTimeMeasure(name:)`
    ///   for every `startTimeMeasure(name:labels:)`.** The SDK keeps in-flight
    ///   measurements in memory and does not impose a cap; an unbalanced caller
    ///   that starts measurements without ending them will accumulate state until
    ///   the next session-idle reset (15 min of inactivity). Treat `start` / `end`
    ///   like `lock` / `unlock` — always pair them, ideally with a `defer`.
    ///
    /// - Parameters:
    ///   - name: Unique identifier. Empty / whitespace-only keys are ignored.
    ///     A duplicate `start` for an in-flight name is also ignored (first wins).
    ///   - labels: Optional labels attached at start; merged with SDK-level
    ///     labels at `end` (start labels win on key collision); encoded into
    ///     `custom_labels`.
    public func startTimeMeasure(name: String, labels: [String: Any]? = nil) {
        if let live = forwardee { return live.startTimeMeasure(name: name, labels: labels) }
        guard self.isInitialized else {
            Log.w("CoralogixRum not initialized — startTimeMeasure ignored")
            return
        }
        self.timeMeasurementTracker?.startMeasurement(key: name, labels: labels)
    }

    /// Ends a measurement and emits a custom-measurement span. No-op if the
    /// key was never started, was already ended, or the session has gone idle.
    ///
    /// Mirrors the Browser SDK signature exactly — labels are supplied at
    /// `start` and merged at `end`; this method takes no labels argument.
    ///
    /// - Important: Pair every `startTimeMeasure(name:labels:)` with exactly one
    ///   `endTimeMeasure(name:)`. Leaked starts persist in memory until the
    ///   session goes idle.
    public func endTimeMeasure(name: String) {
        if let live = forwardee { return live.endTimeMeasure(name: name) }
        guard self.isInitialized else {
            Log.w("CoralogixRum not initialized — endTimeMeasure ignored")
            return
        }
        guard let result = self.timeMeasurementTracker?.endMeasurement(key: name) else {
            return
        }
        self.emitTimedMeasurement(name: name, durationMs: result.durationMs, labels: result.labels)
    }

    private func emitTimedMeasurement(name: String, durationMs: Double, labels: [String: Any]?) {
        let span = self.makeSpan(event: .customMeasurement, source: nil, severity: .info)
        span.setAttribute(key: Keys.name.rawValue, value: name)
        span.setAttribute(key: Keys.value.rawValue, value: durationMs)
        let merged = mergedCustomLabels(layer: labels)
        if !merged.isEmpty {
            let json = Helper.convertDictionaryToJsonString(dict: merged)
            if !json.isEmpty {
                span.setAttribute(key: Keys.customLabels.rawValue, value: json)
            }
        }
        span.end()
    }

    /// Merges SDK-level labels with the per-measurement layer. Layer wins on key collision —
    /// callers can override SDK-level labels for a specific measurement.
    private func mergedCustomLabels(layer: [String: Any]?) -> [String: Any] {
        let base = self.options?.labels ?? [:]
        guard let layer = layer, !layer.isEmpty else { return base }
        return base.merging(layer) { _, fromLayer in fromLayer }
    }

    /// Returns a tracer for manual custom spans (API naming aligned with the Coralogix Browser SDK: `startCustomSpan`, `endSpan`).
    ///
    /// CX-35956: Returns `nil` when the SDK is not initialized, `traceParentInHeader` is not configured with `enable: true`,
    /// or a custom tracer was already obtained (singleton until `shutdown()`). The issuance check is locked so concurrent calls cannot both obtain a tracer.
    ///
    /// - Parameter ignoredInstruments: When starting a global span via this tracer, listed instruments do not inherit that global trace (CX-35955); auto spans for those types use `setNoParent()`.
    public func getCustomTracer(ignoredInstruments: Set<CoralogixIgnoredInstrument> = []) -> CoralogixCustomTracer? {
        if let live = forwardee { return live.getCustomTracer(ignoredInstruments: ignoredInstruments) }
        guard self.isInitialized else {
            Log.w("Coralogix RUM is not initialized — getCustomTracer unavailable")
            return nil
        }
        guard let opts = self.options else {
            Log.w("getCustomTracer unavailable — exporter options missing (SDK may not be fully initialized)")
            return nil
        }
        guard let tpDict = opts.traceParentInHeader else {
            Log.w("traceParentInHeader must be enabled to use custom tracer")
            return nil
        }
        let traceParent = TraceParentInHeader(params: tpDict)
        guard traceParent.enable else {
            Log.w("traceParentInHeader must be enabled to use custom tracer")
            return nil
        }
        Self.customTracerIssuanceLock.lock()
        defer { Self.customTracerIssuanceLock.unlock() }
        guard !CoralogixRum.customTracerIssued else {
            Log.w("Custom tracer already exists")
            return nil
        }
        CoralogixRum.customTracerIssued = true
        return CoralogixCustomTracer(rum: self, ignoredInstruments: ignoredInstruments)
    }
    
    // MARK: - Spans & Attributes
    internal var options: CoralogixExporterOptions? { return self.coralogixExporter?.getOptions() }
    
    internal func addUserMetadata(to span: inout any Span) {
        guard let options = self.options else { return }
        span.setAttribute(key: Keys.userId.rawValue, value: options.userContext?.userId ?? "")
        span.setAttribute(key: Keys.userName.rawValue, value: options.userContext?.userName ?? "")
        span.setAttribute(key: Keys.userEmail.rawValue, value: options.userContext?.userEmail ?? "")
        span.setAttribute(key: Keys.environment.rawValue, value: options.environment)
    }

    /// Current and previous session IDs plus user and environment — shared by `makeSpan` and manual custom spans.
    internal func addRumCorrelationMetadata(to span: inout any Span) {
        addSessionAndPrevSessionMetadata(to: &span)
        addUserMetadata(to: &span)
        addViewMetadata(to: &span)
        addAppStateMetadata(to: &span)
    }

    /// Freezes the app's state onto the span at creation, so an event made in the foreground and
    /// exported after the app went to the background still reports the foreground. Left out while
    /// the state is unknown: a missing flag means unknown, not foreground.
    private func addAppStateMetadata(to span: inout any Span) {
        guard let isForeground = self.coralogixExporter?.getAppStateManager().isForeground else { return }
        span.setAttribute(key: Keys.spanIsForeground.rawValue, value: isForeground)
    }

    /// Freezes the active view onto the span at creation so export attributes it to the screen
    /// it happened on, not the live view up to 2s later. Name is always stamped (empty when no
    /// view) so its presence marks an SDK span; absent → CxRumBuilder reads the live ViewManager.
    internal func addViewMetadata(to span: inout any Span) {
        guard let viewManager = self.coralogixExporter?.getViewManager() else { return }
        span.setAttribute(key: Keys.spanViewName.rawValue, value: viewManager.currentViewName ?? Keys.undefined.rawValue)
        if let viewNumber = viewManager.getViewNumber() {
            span.setAttribute(key: Keys.spanViewNumber.rawValue, value: AttributeValue.int(viewNumber))
        }
    }

    private func addSessionAndPrevSessionMetadata(to span: inout any Span) {
        guard let sessionManager = self.coralogixExporter?.getSessionManager() else { return }
        for attr in sessionManager.sessionSpanAttributes() {
            span.setAttribute(key: attr.key, value: attr.value)
        }
    }
    
    private func displayCoralogixWord() {
        var coralogixText = """
           [CORALOGIX]
           Version: \(Global.sdk.rawValue)
           Swift Version: \(Global.swiftVersion.rawValue)
           Support: iOS, tvOS\n\n
           """
        
        if !CoralogixRum.mobileSDK.sdkFramework.isNative {
            coralogixText += """
               Hybrid Version: \(CoralogixRum.mobileSDK.sdkFramework.version)\n\n
               """
        }
        print(coralogixText)
    }
    
    /// Maps auto-instrumented `CoralogixEventType` values to `CoralogixIgnoredInstrument` (CX-35955).
    private static func ignoredInstrument(forAutoSpanEvent event: CoralogixEventType) -> CoralogixIgnoredInstrument? {
        switch event {
        case .networkRequest: return .networkRequests
        case .userInteraction: return .userInteractions
        case .error: return .errors
        default:
            // Event types without a mapping never use `ignoredInstruments`; they follow the global parent policy in `applyAutoInstrumentationParentPolicy`.
            return nil
        }
    }

    /// CX-35955: opt out of global trace when this event type is in the active global's `ignoredInstruments`.
    /// CX-35954: when a global span is registered, always explicitly set it as parent. The default `.currentSpan`
    /// behavior relies on `os_activity` thread-local context which doesn't propagate reliably across swizzle
    /// boundaries or closures — `activeSpan` is often nil even when a global is active.
    private static func applyAutoInstrumentationParentPolicy(builder: SpanBuilder, event: CoralogixEventType) {
        if let ignored = ignoredInstrument(forAutoSpanEvent: event),
           CoralogixCustomGlobalSpanRegistry.shared.shouldBreakTraceInheritance(for: ignored) {
            _ = builder.setNoParent()
            return
        }
        if let global = CoralogixCustomGlobalSpanRegistry.shared.registeredGlobalForAutoInstrumentationParent() {
            _ = builder.setParent(global)
        }
    }

    /// - Parameter source: `nil` for every event that is not an error, a log or a network request —
    ///   those leave `event_context.source` out, as the browser SDK does. Deliberately has no default,
    ///   so a new error path cannot drop its source by omission.
    /// - Parameter startsNewTrace: the span starts a trace of its own instead of following the
    ///   parent policy. Used for an event reported on a later launch than the one it happened in,
    ///   which the current launch's spans have nothing to do with.
    internal func makeSpan(event: CoralogixEventType,
                           source: EventSource?,
                           severity: CoralogixLogSeverity,
                           startTime: Date? = nil,
                           startsNewTrace: Bool = false) -> any Span {
        let builder = tracerProvider().spanBuilder(spanName: Keys.iosSdk.rawValue)
        if startsNewTrace {
            _ = builder.setNoParent()
        } else {
            Self.applyAutoInstrumentationParentPolicy(builder: builder, event: event)
        }
        if let startTime {
            _ = builder.setStartTime(time: startTime)
        }
        var span = builder.startSpan()
        span.setAttribute(key: Keys.eventType.rawValue, value: event.rawValue)
        if let source {
            span.setAttribute(key: Keys.source.rawValue, value: source.rawValue)
        }
        span.setAttribute(key: Keys.severity.rawValue, value: AttributeValue.int(severity.rawValue))
        addRumCorrelationMetadata(to: &span)
        return span
    }
}
