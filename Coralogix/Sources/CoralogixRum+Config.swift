//
//  CoralogixRum+Config.swift
//  Coralogix
//
//  The configuration the live SDK runs with, as a read-only copy for the app to look at.
//  It never carries the public key, the domain, the proxy, user context, labels or any callback.
//

import Foundation

/// A read-only copy of the options the live SDK was initialized with, minus anything secret.
public struct CoralogixRumConfig {
    public let application: String
    public let version: String
    public let environment: String
    public let debug: Bool
    public let sessionSampleRate: Int
    public let excludeFromSampling: Set<ExcludableInstrumentation>
    public let alwaysTrackSessionsWithErrors: Bool
    public let onlyWithErrorConfig: SessionWithErrorConfig
    public let instrumentations: [CoralogixExporterOptions.InstrumentationType: Bool]?
    public let mobileVitals: [CoralogixExporterOptions.MobileVitalsType: Bool]?
    public let ignoreUrls: [String]?
    public let ignoreErrors: [String]?
    public let collectIPData: Bool
    public let traceParentInHeader: [String: Any]?
    /// Header capture rules. They hold header names only, never header values.
    public let networkExtraConfig: [NetworkCaptureRule]?
    public let urlMasking: UrlMaskingOptions
    public let enableSwizzling: Bool

    init(_ options: CoralogixExporterOptions) {
        application = options.application
        version = options.version
        environment = options.environment
        debug = options.debug
        sessionSampleRate = options.sdkSampler.sampleRate
        excludeFromSampling = options.excludeFromSampling
        alwaysTrackSessionsWithErrors = options.alwaysTrackSessionsWithErrors
        onlyWithErrorConfig = options.onlyWithErrorConfig
        instrumentations = options.instrumentations
        mobileVitals = options.mobileVitals
        ignoreUrls = options.ignoreUrls
        ignoreErrors = options.ignoreErrors
        collectIPData = options.collectIPData
        traceParentInHeader = options.traceParentInHeader
        networkExtraConfig = options.networkExtraConfig
        urlMasking = options.urlMasking
        enableSwizzling = options.enableSwizzling
    }
}

extension CoralogixRum {
    /// The live SDK's configuration; nil before init, after `shutdown()` and after an init that failed.
    public static func getConfig() -> CoralogixRumConfig? {
        // Never lifecycleLock: reading the config must not wait for an init or shutdown in progress.
        liveInstanceLock.lock()
        let live = isInitialized ? liveInstance : nil
        liveInstanceLock.unlock()
        return live?.options.map(CoralogixRumConfig.init)
    }
}
