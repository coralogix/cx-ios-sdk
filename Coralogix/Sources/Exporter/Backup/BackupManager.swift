//
//  BackupManager.swift
//  Coralogix
//

import Foundation

/// Keeps the events sessions have to send later (`BackupStore`) and sends them (`BackupSender`).
///
/// Which events a session keeps, and when they are to be sent, is for the caller to decide: this
/// only stores and sends.
final class BackupManager {
    let store: BackupStore
    private let sender: BackupSender

    init(directory: URL,
         writer: BackupFileWriting = PosixFileWriter(),
         clock: DeliveryClock = SystemDeliveryClock(),
         backgroundTasks: BackgroundTaskRunning = ApplicationBackgroundTaskRunner(),
         isOnline: @escaping () -> Bool,
         upload: @escaping ([[String: Any]]) -> SpanUploadResult,
         cancelUpload: @escaping () -> Void) {
        let store = BackupStore(directory: directory, writer: writer)
        self.store = store
        self.sender = BackupSender(store: store, clock: clock, backgroundTasks: backgroundTasks,
                                   isOnline: isOnline, upload: upload, cancelUpload: cancelUpload)
    }

    /// Sends what `sessionIds` keep, after any already being sent. Does not block.
    func send(_ sessionIds: [String]) {
        sender.start(sessionIds)
    }

    /// Ends sending for this SDK instance, then lets go of its files: what is left stays on disk
    /// for a later launch, or a later instance.
    func shutDown() {
        sender.stop { [store] in store.relinquish() }
    }

    /// Test hook: see `BackupSender.waitUntilSettled`.
    func waitUntilSettled() {
        sender.waitUntilSettled()
    }
}
