//
//  NetworkRequestSampling.swift
//
//  Created by Coralogix DEV TEAM on 29/10/2026.
//

import Foundation

/// The `traceparent` sampled flag for a network request a hybrid wrapper sends itself, with the session
/// and the app state the request starts in. Returned by `CoralogixRum.networkRequestSampling()`; the
/// values go back with the report as `traceparentSampled`, `traceparentSessionId` and `isForeground`.
public struct NetworkRequestSampling: Equatable {
    /// The flag to send: `true` → `01`, `false` → `00`.
    public let isSampled: Bool
    /// The session the decision belongs to; `nil` before the SDK is initialized.
    public let sessionId: String?
    /// Whether the app is in the foreground; `nil` while that is not known.
    public let isForeground: Bool?

    public init(isSampled: Bool, sessionId: String?, isForeground: Bool? = nil) {
        self.isSampled = isSampled
        self.sessionId = sessionId
        self.isForeground = isForeground
    }
}
