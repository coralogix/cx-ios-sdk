//
//  CrashContextEnvelope.swift
//  Coralogix
//

import Foundation
import CoralogixInternal
#if canImport(CoralogixBootstrap)
import CoralogixBootstrap
#endif

/// The crash context a PLCrashReporter report carries in its custom data, as `CRXCrashContext`
/// wrote it. Decoding is tolerant: anything that is not a version-1 envelope reads as no context,
/// never as an error that loses the crash.
struct CrashContextEnvelope: Equatable {
    static let supportedVersion = 1

    struct Session: Equatable {
        let id: String
        /// Epoch milliseconds. Absent when the session was seeded before the SDK initialized.
        let creationTimeMillis: Int64?
        let sampledIn: Bool?
        /// nil in a report written before the mode was recorded.
        var errorOnly: Bool? = nil
        /// The session before it; nil when there was none, and in a report written before it was recorded.
        var prevSession: PrevSession? = nil
    }

    struct Cxx: Equatable {
        let type: String
        let what: String?
    }

    struct App: Equatable {
        /// nil when the state was not known.
        let isForeground: Bool?
    }

    let session: Session?
    let cxx: Cxx?
    /// nil in a report written before the state was recorded.
    let app: App?

    init?(data: Data?) {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json[Keys.crashContextVersion.rawValue] as? NSNumber)?.intValue == Self.supportedVersion else {
            return nil
        }
        session = (json[Keys.crashContextSession.rawValue] as? [String: Any]).flatMap(Self.session)
        cxx = (json[Keys.crashContextCxx.rawValue] as? [String: Any]).flatMap(Self.cxx)
        app = (json[Keys.crashContextApp.rawValue] as? [String: Any]).map {
            App(isForeground: ($0[Keys.isForeground.rawValue] as? NSNumber)?.boolValue)
        }
    }

    private static func session(_ json: [String: Any]) -> Session? {
        guard let id = json[Keys.sessionId.rawValue] as? String, !id.isEmpty else { return nil }
        return Session(id: id,
                       creationTimeMillis: (json[Keys.crashContextSessionCreationTime.rawValue] as? NSNumber)?.int64Value,
                       sampledIn: (json[Keys.spanSessionSampledIn.rawValue] as? NSNumber)?.boolValue,
                       errorOnly: (json[Keys.spanSessionOnlyWithErrorMode.rawValue] as? NSNumber)?.boolValue,
                       prevSession: (json[Keys.prevSession.rawValue] as? [String: Any]).flatMap(PrevSession.init(crashContext:)))
    }

    private static func cxx(_ json: [String: Any]) -> Cxx? {
        guard let type = json[Keys.type.rawValue] as? String, !type.isEmpty else { return nil }
        return Cxx(type: type, what: json[Keys.crashContextCxxWhat.rawValue] as? String)
    }
}

/// Writes the live session into the crash context, so a crash report names the session it
/// happened in. Called under `SessionManager`'s session lock on every rotation and sampling
/// decision: it only hands a small dictionary to `CRXCrashContext`.
enum CrashContextSession {
    static func write(_ stamp: SessionManager.CrashStamp) {
        var section: [String: Any] = [
            Keys.sessionId.rawValue: stamp.sessionId,
            Keys.crashContextSessionCreationTime.rawValue: Int64(stamp.creationDate.milliseconds),
            Keys.spanSessionSampledIn.rawValue: stamp.sampledIn,
            Keys.spanSessionOnlyWithErrorMode.rawValue: stamp.errorOnly
        ]
        section[Keys.prevSession.rawValue] = stamp.prevSession?.crashContext
        CRXCrashContext.setSection(Keys.crashContextSession.rawValue, value: section)
    }
}

/// Writes the foreground state into the crash context as soon as it changes. The session's record
/// holds it too, but reaches the disk only later, and a crash in the app's own foreground or
/// background handler can end the process first.
enum CrashContextAppState {
    private static let lock = NSLock()

    /// Reads the state under the lock, so the last write always carries the latest one. An unknown
    /// state is written as well, or the session's record would answer with the last known one.
    static func write(_ isForeground: () -> Bool?) {
        lock.lock()
        defer { lock.unlock() }
        CRXCrashContext.setSection(Keys.crashContextApp.rawValue,
                                   value: isForeground().map { [Keys.isForeground.rawValue: $0] } ?? [:])
    }
}
