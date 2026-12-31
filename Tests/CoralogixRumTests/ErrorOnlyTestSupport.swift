//
//  ErrorOnlyTestSupport.swift
//  Coralogix
//

import Foundation
@testable import Coralogix

/// Lets the error-only tests build a buffer with a store of its own, and read that store through it.
extension ErrorOnlyBuffer {
    typealias Metadata = BackupStore.Metadata

    convenience init(maxRumEvents: Int,
                     directory: URL,
                     writer: BackupFileWriting = PosixFileWriter(),
                     clock: DeliveryClock = ErrorOnlyBuffer.defaultClock,
                     maxLeftoverBytes: Int = ErrorOnlyBuffer.defaultMaxLeftoverBytes) {
        self.init(maxRumEvents: maxRumEvents, store: BackupStore(directory: directory, writer: writer),
                  clock: clock, maxLeftoverBytes: maxLeftoverBytes)
    }

    func metadata(of sessionId: String) -> Metadata? { store.metadata(of: sessionId) }

    func nextChunk(of sessionId: String, maxEvents: Int, maxBytes: Int) -> BackupStore.Chunk? {
        store.nextChunk(of: sessionId, maxEvents: maxEvents, maxBytes: maxBytes)
    }

    func commit(_ chunk: BackupStore.Chunk) { store.commit(chunk) }

    func maySend(of sessionId: String) -> Bool { store.maySend(of: sessionId) }

    func countFailedUpload(of sessionId: String) { store.countFailedUpload(of: sessionId) }

    func relinquish() { store.relinquish() }
}

typealias ErrorOnlyFileWriting = BackupFileWriting
typealias ErrorOnlyDrain = BackupSender

extension BackupSender {
    convenience init(buffer: ErrorOnlyBuffer,
                     clock: DeliveryClock,
                     backgroundTasks: BackgroundTaskRunning,
                     isOnline: @escaping () -> Bool,
                     upload: @escaping ([[String: Any]]) -> SpanUploadResult,
                     cancelUpload: @escaping () -> Void = {}) {
        self.init(store: buffer.store, clock: clock, backgroundTasks: backgroundTasks,
                  isOnline: isOnline, upload: upload, cancelUpload: cancelUpload)
    }
}

extension CoralogixExporter {
    var errorOnlyDrain: BackupManager { backup }
}
