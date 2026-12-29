//
//  CoralogixRum.swift
//  
//
//  Created by Coralogix DEV TEAM on 03/11/2024.
//

import Foundation
import CoralogixInternal

extension CoralogixRum: CoralogixInterface {
    public func periodicallyCaptureEventTriggered() {
        self.reportScreenshot()
    }
    
    public func hasSessionRecording(_ hasSessionRecording: Bool) {
        self.sessionManager?.hasRecording = hasSessionRecording
    }

    public func sessionWasRecorded(_ sessionId: String) {
        self.sessionManager?.markRecorded(sessionId)
    }
    
    public func isDebug() -> Bool {
        return self.options?.debug ?? false
    }
    
    public func getSessionCreationTimestamp() -> TimeInterval {
        return self.sessionManager?.getSessionMetadata()?.sessionCreationDate ?? 0
    }
    
    public func getApplication() -> String {
        return self.options?.application ?? ""
    }
    
    public func getCoralogixDomain() -> String {
        return self.options?.coralogixDomain.rawValue ?? ""
    }
    
    public func getProxyUrl() -> String {
        return self.options?.proxyUrl ?? ""
    }
    
    public func getPublicKey() -> String {
        return self.options?.publicKey ?? ""
    }
    
    public func getSessionID() -> String {
        return self.sessionManager?.getSessionMetadata()?.sessionId ?? ""
    }
    
    public func reportError(_ error: String) {
        // Error reported to session replay
    }
    
    public func initializeSessionReplay() {
        SdkManager.shared.register(coralogixInterface: self)
        
        self.sessionManager?.sessionChangedCallback = { sessionId in
            guard let sessionReplay = SdkManager.shared.getSessionReplay() else {
                Log.e("Failed to get Session Recording ")
                return
            }
            sessionReplay.update(sessionId: sessionId)
        }
    }

    /// Session replay outlives a shutdown. No rotation starts this instance's first session, so
    /// without this it would go on recording into the session of the one before. Needs the options:
    /// replay reads the server and the key back when its session changes.
    func moveSessionReplayToFirstSession() {
        if let sessionReplay = SdkManager.shared.getSessionReplay(), let sessionId = self.sessionManager?.currentSessionId {
            sessionReplay.update(sessionId: sessionId)
        }
    }
    
    public func startRecording() {
        if let sessionReplay = SdkManager.shared.getSessionReplay() {
            sessionReplay.startRecording()
        } else {
            Log.e("[SessionReplay] is not initialized")
        }
    }
    
    public func stopRecording() {
        if let sessionReplay = SdkManager.shared.getSessionReplay() {
            sessionReplay.stopRecording()
        } else {
            Log.e("[SessionReplay] is not initialized")
        }
    }
    
    public func captureEvent() {
        self.reportScreenshot(isManual: true)
    }
    
    public func isSRRecording() -> Bool {
        if let sessionReplay = SdkManager.shared.getSessionReplay() {
            return sessionReplay.isRecording()
        }
        return false
    }
    
    public func isSRInitialized() -> Bool {
        if let sessionReplay = SdkManager.shared.getSessionReplay() {
            return sessionReplay.isInitialized()
        }
        return false
    }
    
    public func update(sessionId: String) {
        guard let sessionReplay = SdkManager.shared.getSessionReplay() else {
            Log.e("Failed to get Session Recording ")
            return
        }
        sessionReplay.update(sessionId: sessionId)
    }
    
    /// One `screenshot` event for a capture no other event owns: the periodic tick, the host's
    /// manual capture, and a touch's finger-down frame. `properties` travel with the capture (the
    /// tap position the marker is painted from). `isManual` marks the host's own `captureEvent()`:
    /// it is echoed on the event and travels with the capture so an explicit request is not
    /// deduplicated away. A screenshot span exists only to point at a frame, so a dropped capture
    /// emits no span at all — the same rule Android applies, where the screenshot log is reported
    /// only for a frame that shipped.
    internal func reportScreenshot(properties: [String: Any] = [:], isManual: Bool = false) {
        let span = makeSpan(event: .screenshot, source: nil, severity: .info)
        var properties = properties
        if isManual {
            span.setAttribute(key: Keys.isManual.rawValue, value: AttributeValue(true))
            properties[Keys.isManual.rawValue] = true
        }
        self.recordScreenshotForSpan(on: span, extraProperties: properties) { didCapture in
            guard didCapture else {
                Log.d("[SessionReplay] capture produced no frame — screenshot event not reported")
                return
            }
            span.end()
        }
    }
    
    public func isIdle() -> Bool {
        return self.coralogixExporter?.getSessionManager().isIdle ?? false
    }

    public func isSessionSampledIn() -> Bool {
        return self.sessionManager?.isSessionSampledIn ?? false
    }

    public func isSessionErrorOnly() -> Bool {
        return self.sessionManager?.isSessionErrorOnly ?? false
    }
    
    public func getNextScreenshotLocationProperties() -> [String: Any] {
        guard let screenshotManager = self.coralogixExporter?.getScreenshotManager() else {
            Log.e("[CoralogixRum] ScreenshotManager not available")
            return [:]
        }
        return screenshotManager.nextScreenshotLocation.toProperties()
    }
    
    @available(*, deprecated, message: "Use revertScreenshotCounter(page:segmentIndex:).")
    public func revertScreenshotCounter() {
        self.coralogixExporter?.getScreenshotManager().revertScreenshotCounter()
    }

    public func revertScreenshotCounter(page: Int, segmentIndex: Int) {
        let location = ScreenshotLocation(segmentIndex: segmentIndex, page: page, screenshotId: "")
        self.coralogixExporter?.getScreenshotManager().revertScreenshotCounter(for: location)
    }

    public func reportSessionReplayInit(snapshot: [String: Any]) {
        self.createSessionReplayInitSpan(snapshot: snapshot)
    }
}
