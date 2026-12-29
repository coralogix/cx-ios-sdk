//
//  PrevSession.swift
//  Coralogix
//

import Foundation
import CoralogixInternal

/// The session that ended right before another began, as every event of the later one names it
/// (`session_context.prev_session`).
struct PrevSession: Codable, Equatable {
    let id: String
    /// Whole seconds are what the span and the payload keep.
    let creationDate: TimeInterval
    let hasRecording: Bool

    /// This session, once a recording of it reached the server.
    var recorded: PrevSession {
        PrevSession(id: id, creationDate: creationDate, hasRecording: true)
    }

    func getDictionary() -> [String: Any] {
        [
            Keys.sessionId.rawValue: id,
            Keys.sessionCreationDate.rawValue: creationDate.milliseconds,
            Keys.hasRecording.rawValue: hasRecording,
            // A mobile recording is made of screenshots, so there is one exactly when there is the other.
            Keys.hasScreenshot.rawValue: hasRecording
        ]
    }
}

// MARK: - Span attributes

extension PrevSession {
    /// The attributes a span records for `prev`, every key present: a nil value removes one the span
    /// already carries, so it never keeps another session's.
    static func spanAttributes(of prev: PrevSession?) -> [(key: String, value: String?)] {
        [
            (Keys.prevSessionId.rawValue, prev?.id),
            (Keys.prevSessionCreationDate.rawValue, prev.map { String(Int($0.creationDate)) }),
            (Keys.prevSessionHasRecording.rawValue, prev.map { String($0.hasRecording) })
        ]
    }

    /// nil when the span's session followed none.
    init?(otel: SpanDataProtocol) {
        func string(_ key: Keys) -> String? { otel.getAttribute(forKey: key.rawValue) as? String }
        guard let id = string(.prevSessionId), !id.isEmpty,
              let creationDate = string(.prevSessionCreationDate).flatMap(TimeInterval.init) else { return nil }
        self.init(id: id, creationDate: creationDate, hasRecording: string(.prevSessionHasRecording) == "true")
    }
}

// MARK: - Crash context

extension PrevSession {
    var crashContext: [String: Any] {
        [
            Keys.sessionId.rawValue: id,
            Keys.crashContextSessionCreationTime.rawValue: Int64(creationDate.milliseconds),
            Keys.hasRecording.rawValue: hasRecording
        ]
    }

    init?(crashContext json: [String: Any]) {
        guard let id = json[Keys.sessionId.rawValue] as? String, !id.isEmpty,
              let creationTime = json[Keys.crashContextSessionCreationTime.rawValue] as? NSNumber else { return nil }
        self.init(id: id,
                  creationDate: creationTime.doubleValue / 1000,
                  hasRecording: (json[Keys.hasRecording.rawValue] as? NSNumber)?.boolValue ?? false)
    }
}
