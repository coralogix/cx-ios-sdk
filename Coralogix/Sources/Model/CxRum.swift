//
//  CxRum.swift
//
//  Created by Coralogix DEV TEAM on 28/03/2024.
//

import Foundation
import CoralogixInternal

struct CxRum {
    let timeStamp: TimeInterval
    let networkRequestContext: NetworkRequestContext
    let versionMetadata: VersionMetadata
    let sessionContext: SessionContext?
    let prevSessionContext: SessionContext?
    let eventContext: EventContext
    let logContext: LogContext
    let mobileSDK: MobileSDK
    let environment: String
    let traceId: String
    let spanId: String
    let errorContext: ErrorContext
    let deviceContext: DeviceContext
    let deviceState: DeviceState
    let labels: [String: Any]?
    let snapshotContext: SnapshotContext?
    // The one-shot setUserContext token this event's snapshot promotion consumed, if
    // any — the beforeSend drop path in CxSpan.getDictionary() hands it back (re-arms)
    // so the next accepted event still carries the promotion.
    var consumedSnapshotTrigger: PendingSnapshotTrigger? = nil
    // Where build() counted the event: the live counters, or an earlier session's record.
    // A beforeSend drop or severity change undoes the count in the same place.
    var isLiveSession: Bool = true
    let interactionContext: InteractionContext?
    let mobileVitalsContext: MobileVitalsContext?
    let lifeCycleContext: LifeCycleContext?
    let screenShotContext: ScreenshotContext?
    let internalContext: InternalContext?
    let measurementContext: MeasurementContext?
    let fingerPrint: String
    // CX-44687: product-analytics fields at cx_rum top level.
    // `isNavigationEvent` is always emitted; `viewNumber` is nil until the first
    // view appears (early-launch spans omit it).
    let isNavigationEvent: Bool
    let viewNumber: Int?
    // View frozen at span creation; nil → CxRumPayloadBuilder falls back to the live ViewManager.
    let viewName: String?
    // App state frozen at span creation; nil (unknown) leaves `isForeground` out of the payload.
    var isForeground: Bool? = nil
    // UI framework of the screen, frozen at span creation; nil (unknown) leaves it out of the payload.
    var uiFramework: String? = nil
}
