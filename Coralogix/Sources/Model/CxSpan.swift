//
//  CxSpan.swift
//
//  Created by Coralogix DEV TEAM on 28/03/2024.
//

import Foundation
import CoralogixInternal

public class CxSpan {
    let versionMetadata: VersionMetadata
    let applicationName: String
    let subsystemName: String
    let isErrorWithStacktrace: Bool = false
    var severity: Int
    var cxRum: CxRum
    var instrumentationData: InstrumentationData?
    var beforeSend: (([String: Any]) -> [String: Any]?)?
    let viewManager: ViewManager?
    weak var sessionManager: SessionManager?
    
    init?(otel: SpanDataProtocol,
          versionMetadata: VersionMetadata,
          sessionManager: SessionManager,
          networkManager: NetworkProtocol,
          viewManager: ViewManager,
          metricsManager: MetricsManager,
          options: CoralogixExporterOptions) {
        
        self.viewManager = viewManager
        self.applicationName = versionMetadata.appName
        self.versionMetadata = versionMetadata
        self.subsystemName = Keys.cxRum.rawValue
        self.beforeSend = options.beforeSend
        self.sessionManager = sessionManager

        let rumBuilder = CxRumBuilder(otel: otel,
                                      versionMetadata: versionMetadata,
                                      sessionManager: sessionManager,
                                      viewManager: viewManager,
                                      networkManager: networkManager,
                                      options: options)
        // 2. Build the immutable data object.
        // If build() returns nil (missing session attributes), fail initialization
        guard let cxRum = rumBuilder.build() else {
            return nil
        }
        self.cxRum = cxRum
        self.severity = cxRum.eventContext.severity
        
        // `instrumentation_data.otelSpan` enables Tracing ingestion (Browser: traces-exporter + markSpanAsOtelToSend).
        if cxRum.eventContext.type == .networkRequest || cxRum.eventContext.type == .customSpan {
            self.instrumentationData = InstrumentationData(otel: otel, cxRum: cxRum, viewManager: viewManager)
        }
    }
    
    func getDictionary() -> [String: Any]? {
        var result = [String: Any]()
        // Populate the basic metadata
        self.populateBasicMetadata(in: &result)
        
        var payloadBuilder = CxRumPayloadBuilder(rum: self.cxRum, viewManager: self.viewManager)
        let originalCxRum = payloadBuilder.build()
        if beforeSend != nil {
            let subsetOfCxRum = self.createSubsetOfCxRum(from: originalCxRum)
            if let editableCxRum = self.beforeSend?(subsetOfCxRum) {
                var mergedDict = mergeDictionaries(original: originalCxRum, editable: editableCxRum)

                // CX-44686: read-only keys are stripped from the editable subset before
                // beforeSend is called, but a callback could still inject them into the
                // returned dict, causing mergeDictionaries to deep-merge tampered values.
                // Always restore each from originalCxRum so span identity (traceId/spanId),
                // dedup (fingerPrint), runtime constants
                // (mobileSdk/timestamp/platform), and SDK-owned counters (snapshotContext /
                // isSnapshotEvent) cannot be edited or forged.
                for key in CxSpan.restoredCxRumKeys {
                    if let original = originalCxRum[key] {
                        mergedDict[key] = original
                    } else {
                        mergedDict.removeValue(forKey: key)
                    }
                }

                // Restore stripped sessionContext fields (sessionId, sessionCreationDate, prevSession)
                // for the same reason — a callback could inject them inside sessionContext.
                // isSessionSampledIn stays VISIBLE in the subset (callbacks filter on it —
                // that's its purpose) but is restored here so it's read-only: it records
                // the SDK's sampling decision for the session, not an editable field.
                // If the callback corrupted sessionContext to a non-dict value
                // (e.g. returned a string), mergeDictionaries replaced our dict with it
                // entirely; restore the whole original sessionContext in that case so
                // sessionId/sessionCreationDate aren't lost downstream.
                if let originalSession = originalCxRum[Keys.sessionContext.rawValue] as? [String: Any] {
                    if var mergedSession = mergedDict[Keys.sessionContext.rawValue] as? [String: Any] {
                        mergedSession[Keys.sessionId.rawValue] = originalSession[Keys.sessionId.rawValue]
                        mergedSession[Keys.sessionCreationDate.rawValue] = originalSession[Keys.sessionCreationDate.rawValue]
                        mergedSession[Keys.prevSession.rawValue] = originalSession[Keys.prevSession.rawValue]
                        mergedSession[Keys.isSessionSampledIn.rawValue] = originalSession[Keys.isSessionSampledIn.rawValue]
                        // Visible and read-only like isSessionSampledIn. hasError is stamped only
                        // after beforeSend, so the original never has it and a forged one goes.
                        mergedSession[Keys.onlyWithErrorMode.rawValue] = originalSession[Keys.onlyWithErrorMode.rawValue]
                        mergedSession[Keys.hasError.rawValue] = originalSession[Keys.hasError.rawValue]
                        mergedDict[Keys.sessionContext.rawValue] = mergedSession
                    } else {
                        mergedDict[Keys.sessionContext.rawValue] = originalSession
                    }
                }

                // interaction_context.is_masked_element is an SDK observation and stays
                // VISIBLE in the subset (callbacks key their masking policy on it — that's
                // its purpose) but is restored here so it's read-only: it records what the
                // SDK saw, and a forged value would corrupt the audit trail the flag exists
                // to provide. Same visible-read-only treatment as isSessionSampledIn.
                if let originalInteraction = originalCxRum[Keys.interactionContext.rawValue] as? [String: Any] {
                    if var mergedInteraction = mergedDict[Keys.interactionContext.rawValue] as? [String: Any] {
                        mergedInteraction[Keys.isMaskedElement.rawValue] = originalInteraction[Keys.isMaskedElement.rawValue]
                        mergedDict[Keys.interactionContext.rawValue] = mergedInteraction
                    } else {
                        mergedDict[Keys.interactionContext.rawValue] = originalInteraction
                    }
                }

                // Sync severity from editableCxRum to both the top-level field and
                // mergedDict[eventContext][severity] so they remain consistent.
                // parseSeverity accepts Int or numeric String (matching the OTEL init path)
                // and falls back to the original value so a missing/unparseable severity
                // is treated as "no change" rather than silently skipping reconciliation.
                //
                // Priority: eventContext[severity] → top-level editableCxRum[severity] → original.
                // This covers the case where beforeSend removes eventContext entirely but
                // still sets a top-level severity key.
                let editableEventContext = editableCxRum[Keys.eventContext.rawValue] as? [String: Any]
                let severitySource = editableEventContext?[Keys.severity.rawValue]
                    ?? editableCxRum[Keys.severity.rawValue]
                let newSeverity = CxSpan.parseSeverity(severitySource, fallback: self.cxRum.eventContext.severity)

                // Only write when the value actually changed to avoid a no-op overwrite
                // (e.g. when beforeSend returns an eventContext without a severity key,
                // parseSeverity returns the original value via fallback).
                if newSeverity != self.cxRum.eventContext.severity {
                    result[Keys.severity.rawValue] = newSeverity
                }

                // Write the normalised Int back into mergedDict so that
                // text.cxRum.eventContext.severity matches the top-level severity.
                if var ecDict = mergedDict[Keys.eventContext.rawValue] as? [String: Any] {
                    ecDict[Keys.severity.rawValue] = newSeverity
                    mergedDict[Keys.eventContext.rawValue] = ecDict
                }

                // Assign mergedDict before updateSnapshotErrorCount, which re-assigns
                // result[Keys.text.rawValue] to patch snapshotContext.errorCount in place.
                result[Keys.text.rawValue] = [Keys.cxRum.rawValue: mergedDict]

                // BUGV2-5379: adjust errorCount when beforeSend changes severity across the Error boundary.
                // Runs unconditionally so the counter stays correct even when beforeSend removes
                // eventContext and expresses the severity change at the top level instead.
                // Capture sessionManager once so the counter mutation and the error-count
                // read inside adjustErrorCount see the same object (closes the TOCTOU
                // window that the weak var would otherwise leave open).
                let errorSeverity = CoralogixLogSeverity.error.rawValue
                let wasError = self.cxRum.eventContext.severity == errorSeverity
                let isNowError = newSeverity == errorSeverity
                if wasError != isNowError, let sm = sessionManager,
                   let errorCount = adjustErrorCount(incrementing: isNowError, sessionManager: sm) {
                    updateSnapshotErrorCount(in: &result, errorCount: errorCount)
                }
            } else {
                // BUGV2-5379: span dropped by beforeSend — undo error increment if it was an Error
                if self.cxRum.eventContext.severity == CoralogixLogSeverity.error.rawValue,
                   let sm = sessionManager {
                    adjustErrorCount(incrementing: false, sessionManager: sm)
                }
                // Same compensation for the setUserContext promotion: this span consumed
                // the one-shot token, so hand it back and let the next accepted event
                // carry the snapshot. The restore is guarded — a token from a rotated-out
                // session is discarded, and one that raced a newer setUserContext never
                // displaces the fresher arm.
                if let consumedTrigger = self.cxRum.consumedSnapshotTrigger {
                    sessionManager?.restorePendingSnapshotTrigger(consumedTrigger)
                }
                return nil
            }
        } else {
            result[Keys.text.rawValue] = [Keys.cxRum.rawValue: originalCxRum]
        }
        
        // Add instrumentation data if applicable
        self.addInstrumentationData(to: &result)
        return result
    }
    
    private func populateBasicMetadata(in result: inout [String: Any]) {
        result[Keys.versionMetaData.rawValue] = versionMetadata.getDictionary()
        result[Keys.applicationName.rawValue] = self.applicationName
        result[Keys.subsystemName.rawValue] = self.subsystemName
        result[Keys.severity.rawValue] = self.severity
        result[Keys.timestamp.rawValue] = self.cxRum.timeStamp.milliseconds
    }
    
    private func addInstrumentationData(to result: inout [String: Any]) {
        guard cxRum.eventContext.type == .networkRequest || cxRum.eventContext.type == .customSpan,
              var instrumentationData = self.instrumentationData?.getDictionary() else {
            return
        }
        // CX-44686: rebuild `otelSpan.attributes` from the FINAL cx_rum dictionary
        // (post-`beforeSend` mergedDict) so customer modifications propagate into both
        // `text.cx_rum` and `instrumentation_data`. Gated on `beforeSend != nil` because
        // the cx_rum dict is a lossy view of the struct (e.g. CxRumPayloadBuilder omits
        // `error_context` for non-`.error` events) — rebuilding unconditionally would
        // silently drop those struct-only fields for customers who don't use beforeSend.
        if self.beforeSend != nil,
           var otelSpanDict = instrumentationData[Keys.otelSpan.rawValue] as? [String: Any],
           let textDict = result[Keys.text.rawValue] as? [String: Any],
           let finalCxRumDict = textDict[Keys.cxRum.rawValue] as? [String: Any] {
            otelSpanDict[Keys.attributes.rawValue] = OtelSpan.buildRumContextAttributes(
                fromCxRumDict: finalCxRumDict,
                viewManager: self.viewManager,
                sdkVersion: self.cxRum.mobileSDK.sdkFramework.version
            )
            instrumentationData[Keys.otelSpan.rawValue] = otelSpanDict
        }
        result[Keys.instrumentationData.rawValue] = instrumentationData
    }
    
    func mergeDictionaries(original: [String: Any], editable: [String: Any]) -> [String: Any] {
        var mergedDict = original

        for (key, value) in editable {
            if let existingValue = mergedDict[key] {
                // If both values are dictionaries, merge them recursively
                if let existingDict = existingValue as? [String: Any], let newDict = value as? [String: Any] {
                    mergedDict[key] = mergeDictionaries(original: existingDict, editable: newDict)
                } else {
                    // If the key already exists and is not a dictionary, overwrite with the new value
                    mergedDict[key] = value
                }
            } else {
                // If the key does not exist in dict1, add the new key-value pair
                mergedDict[key] = value
            }
        }

        return mergedDict
    }
    
    /// Valid severity range (CoralogixLogSeverity: debug=1 through critical=6).
    private static let validSeverityRange = 1...6

    /// Normalizes a severity value supplied by beforeSend into an Int.
    /// Accepts Int directly or a numeric String (matching the OTEL attribute initializer path).
    /// Returns `fallback` when the value is nil, non-numeric, out of valid range (1-6), or an unrecognised type.
    private static func parseSeverity(_ value: Any?, fallback: Int) -> Int {
        let parsed = (value as? Int) ?? (value as? String).flatMap(Int.init)
        return parsed.flatMap { validSeverityRange.contains($0) ? $0 : nil } ?? fallback
    }

    /// Moves this event's error count by one on the session it was counted on at build: that
    /// session's persisted record, and for the live session its counters as well. Returns the
    /// resulting count, or nil when a retired session has no record, in which case its event
    /// carries no snapshot to patch.
    @discardableResult
    private func adjustErrorCount(incrementing: Bool, sessionManager: SessionManager) -> Int? {
        let record = cxRum.sessionContext.flatMap {
            sessionManager.snapshotStore.adjustErrorCount(of: $0.sessionId, by: incrementing ? 1 : -1)
        }
        guard cxRum.isLiveSession else { return record?.errorCount }
        if incrementing {
            sessionManager.incrementErrorCounter()
        } else {
            sessionManager.decrementErrorCounter()
        }
        return sessionManager.getErrorCount()
    }

    private func updateSnapshotErrorCount(in result: inout [String: Any], errorCount: Int) {
        guard var textDict = result[Keys.text.rawValue] as? [String: Any],
              var cxRumDict = textDict[Keys.cxRum.rawValue] as? [String: Any] else {
            return
        }
        // Fall back to an empty dict if snapshotContext is absent, NSNull, or a non-dict type,
        // so errorCount is always written after beforeSend runs.
        var snapshotDict = (cxRumDict[Keys.snapshotContext.rawValue] as? [String: Any]) ?? [:]
        snapshotDict[Keys.errorCount.rawValue] = errorCount
        cxRumDict[Keys.snapshotContext.rawValue] = snapshotDict
        textDict[Keys.cxRum.rawValue] = cxRumDict
        result[Keys.text.rawValue] = textDict
    }

    // CX-44686: keys the customer's `beforeSend` callback must not see or modify.
    // Restored from the original cx_rum after `mergeDictionaries` so a callback that
    // injects any of them in its return dict cannot tamper with span identity, dedup,
    // or SDK-owned counters.
    //
    // CX-44687:
    // - `view_number` is an SDK-owned sequence counter (per-session navigation
    //   step); read-only because a callback injecting a value would silently
    //   corrupt downstream funnel analysis.
    // - `isNavigationEvent` records the SDK's observation at build time — "did
    //   the SDK detect a navigation?". Read-only so the SDK's value survives
    //   the merge regardless of what the customer does. Deliberately NOT
    //   recomputed from the post-merge `event_context.type`: the flag is an
    //   immutable historical fact about what the SDK saw, not a derived
    //   property of the (possibly customer-relabeled) final type. If the
    //   customer rewrites the type via `beforeSend`, the two fields can
    //   diverge — that's by design (product-analytics consumers should filter
    //   on the flag for "was this actually a navigation").
    static let readOnlyCxRumKeys: [String] = [
        Keys.snapshotContext.rawValue,
        Keys.isSnapshotEvent.rawValue,
        Keys.mobileSdk.rawValue,
        Keys.tvSdk.rawValue,
        Keys.timestamp.rawValue,
        Keys.traceId.rawValue,
        Keys.spanId.rawValue,
        Keys.fingerPrint.rawValue,
        Keys.prevSession.rawValue,
        Keys.platform.rawValue,
        Keys.viewNumber.rawValue,
        Keys.isNavigationEvent.rawValue
    ]

    // Top-level keys the callback sees but cannot change: restored like `readOnlyCxRumKeys`, never
    // stripped. `isForeground` is there to decide on (dropping background events, say), and it
    // records what the SDK observed when the event was made.
    static let visibleReadOnlyCxRumKeys: [String] = [
        Keys.isForeground.rawValue
    ]

    private static let restoredCxRumKeys = readOnlyCxRumKeys + visibleReadOnlyCxRumKeys

    func createSubsetOfCxRum(from originalCxRum: [String: Any]) -> [String: Any] {
        var editableCxRum = originalCxRum
        // Remove the session's identity, and the previous one's, from sessionContext
        if var sessionContext = editableCxRum[Keys.sessionContext.rawValue] as? [String: Any] {
            sessionContext.removeValue(forKey: Keys.sessionCreationDate.rawValue)
            sessionContext.removeValue(forKey: Keys.sessionId.rawValue)
            sessionContext.removeValue(forKey: Keys.prevSession.rawValue)
            editableCxRum[Keys.sessionContext.rawValue] = sessionContext
        }

        for key in CxSpan.readOnlyCxRumKeys {
            editableCxRum.removeValue(forKey: key)
        }

        return editableCxRum
    }
}

public struct VersionMetadata {
    let appName: String
    let appVersion: String
    
    func getDictionary() -> [String: Any] {
        return [Keys.appName.rawValue: self.appName, Keys.appVersion.rawValue: self.appVersion]
    }
}

protocol KeyChainProtocol: AnyObject {
    func readStringFromKeychain(service: String, key: String) -> String?
    func writeStringToKeychain(service: String, key: String, value: String)
    /// CX-44687: removes the entry entirely. Use when an optional value transitions
    /// to nil — writing an empty-string sentinel is fragile (a future presence-check
    /// caller would mistake "" for a real value, and a protocol impl that no-ops on
    /// empty writes would leave stale data behind). Implementations must treat
    /// "entry not found" as success (the post-condition is "entry absent").
    func deleteFromKeychain(service: String, key: String)
}

public struct SessionMetadata {
    var sessionId: String
    var sessionCreationDate: TimeInterval
    var oldSessionId: String?
    var oldSessionTimeInterval: TimeInterval?
    /// Sampling decision of the previous launch's session, recovered from the keychain.
    /// nil when the prior launch predates the persisted value — treated as sampled-in,
    /// since a recovered crash misclassified as sampled-out could be dropped by a
    /// customer's beforeSend filter.
    var oldSessionSampledIn: Bool?
    /// Whether the previous launch's session was held until an error; nil when that launch
    /// predates the persisted value.
    var oldSessionErrorOnly: Bool?
    
    init(sessionId: String, sessionCreationDate: TimeInterval, using keychain: KeyChainProtocol) {
        self.sessionId = sessionId
        self.sessionCreationDate = sessionCreationDate
        self.loadPrevSession(keychain: keychain)
    }
    
    mutating func resetSessionMetadata() {
        self.sessionId = ""
        self.sessionCreationDate = 0
    }
    
    mutating func loadPrevSession(keychain: KeyChainProtocol) {
        let newPid = getpid()
        
        if keychain.readStringFromKeychain(service: Keys.service.rawValue, key: Keys.pid.rawValue) != nil,
           let oldSessionId = keychain.readStringFromKeychain(service: Keys.service.rawValue,
                                                               key: Keys.keySessionId.rawValue),
           let oldSessionTimeInterval = keychain.readStringFromKeychain(service: Keys.service.rawValue,
                                                                         key: Keys.keySessionTimeInterval.rawValue) {
            self.oldSessionId = oldSessionId
            self.oldSessionTimeInterval = TimeInterval(oldSessionTimeInterval)
            // Optional on purpose: launches recorded by SDK versions that predate the
            // persisted decision have no entry; SessionManager defaults those to true.
            self.oldSessionSampledIn = keychain.readStringFromKeychain(service: Keys.service.rawValue,
                                                                       key: Keys.keySessionSampledIn.rawValue)
                .map { $0 == "true" }
            self.oldSessionErrorOnly = keychain.readStringFromKeychain(service: Keys.service.rawValue,
                                                                       key: Keys.keySessionOnlyWithErrorMode.rawValue)
                .map { $0 == "true" }
        }
        
        keychain.writeStringToKeychain(service: Keys.service.rawValue,
                                        key: Keys.pid.rawValue,
                                        value: String(newPid))
        // CX-44687: companion to PID — uniquely identifies this process instance
        // for PID-recycling detection (see ViewManager.init).
        keychain.writeStringToKeychain(service: Keys.service.rawValue,
                                        key: Keys.bootUUID.rawValue,
                                        value: Global.processBootUUID)
        keychain.writeStringToKeychain(service: Keys.service.rawValue,
                                        key: Keys.keySessionId.rawValue,
                                        value: sessionId)
        keychain.writeStringToKeychain(service: Keys.service.rawValue,
                                        key: Keys.keySessionTimeInterval.rawValue,
                                        value: String(sessionCreationDate))
    }
}
