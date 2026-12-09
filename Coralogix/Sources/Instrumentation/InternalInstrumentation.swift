//
//  InternalInstrumentation.swift
//  Coralogix
//
//  Created by Tomer Har Yoffi on 08/09/2025.
//

import Foundation
import CoralogixInternal

extension CoralogixRum {
    /// Startup's `init`, stamped with whichever session is live once the tracer exists. A rotation
    /// earlier in startup cannot send one — its span would reach no exporter — so the state stays
    /// `pending` until here and this call reports whatever session that rotation left.
    internal func emitStartupInitSpan() {
        self.initSpanLock.lock()
        if self.initSpanState == .pending {
            self.initSpanState = .active
        }
        self.initSpanLock.unlock()
        self.emitInitSpan()
    }

    /// Sends `init` again for the session a rotation has just started — idle timeout, maximum
    /// session duration or `createNewSession()` — so every session reports the SDK's configuration,
    /// not only the first one of the process. Whether it uploads is the exporter's call, exactly as
    /// for startup's: a sampled-out session drops it unless something is excluded from sampling.
    ///
    /// Skipped while the session is idle: the exporter discards everything until activity resumes,
    /// and that activity rotates the session again, so the `init` is left for that rotation instead
    /// of being spent on a span that never uploads.
    internal func emitInitSpanOnRotation() {
        guard self.sessionManager?.isIdle == false else { return }
        self.emitInitSpan()
    }

    /// At most one `init` per session, keyed by the session the span was actually stamped with,
    /// never the id a rotation announced: another rotation can land in between, and keying on the
    /// wrong one either loses a session's `init` or sends it twice. A span that is not sent is
    /// never ended, so it never reaches the exporter.
    ///
    /// The span is built before `initSpanLock` is taken because building it reads session metadata,
    /// which can rotate the session and fire the rotation callback synchronously on this thread —
    /// re-entering here with the lock held would deadlock.
    private func emitInitSpan() {
        // Cheap early out so nothing is built before startup or after shutdown.
        self.initSpanLock.lock()
        let active = self.initSpanState == .active
        self.initSpanLock.unlock()
        guard active else { return }

        let span = makeSpan(event: .internalKey, source: nil, severity: .info)
        let sessionId = (span as? any ReadableSpan)?.toSpanData().attributes[Keys.sessionId.rawValue]?.description

        // Only with no session metadata. Not sent: the exporter drops every event without a session.
        guard let sessionId else {
            Log.w("[InternalInstrumentation] init not sent: no session to report it in")
            return
        }

        self.initSpanLock.lock()
        let send = self.initSpanState == .active && sessionId != self.lastInitSessionId
        if send {
            self.lastInitSessionId = sessionId
        }
        self.initSpanLock.unlock()

        guard send else { return }
        span.end()
    }

    /// Emits the session-replay init log (CX-44984). The snapshot rides on the span as a JSON
    /// string and is decoded back into `internal_context` in `CxRumBuilder.buildInternalContext`.
    internal func createSessionReplayInitSpan(snapshot: [String: Any]) {
        var span = makeSpan(event: .internalKey, source: nil, severity: .info)
        span.setAttribute(key: Keys.internalEventType.rawValue, value: Keys.sessionReplayInit.rawValue)
        span.setAttribute(key: Keys.internalEventData.rawValue,
                          value: Helper.convertDictionaryToJsonString(dict: snapshot))
        span.end()
    }
}
