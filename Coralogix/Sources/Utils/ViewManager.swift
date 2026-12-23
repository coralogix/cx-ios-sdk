//
//  ViewManager.swift
//
//
//  Created by Coralogix DEV TEAM on 16/05/2024.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

public class ViewManager {
    var keyChain: KeyChainProtocol?
    var prevViewName: String?
    var visibleView: CXView?
    var uniqueViewsPerSession: Set<String>
    // CX-44687: sequence index of the active view within the current session.
    // Starts nil (omitted on events fired before any view appears). The first
    // appearance sets it to 0; subsequent name-differing appearances increment.
    // Persisted to Keychain so a same-session restore (in-process re-init where
    // SessionContext rolls back to the previous session via pid match) recovers
    // the counter rather than starting over.
    private var viewNumber: Int?

    private let queueKey = DispatchSpecificKey<Void>()
    private let syncQueue: DispatchQueue

    init(keyChain: KeyChainProtocol?) {
        self.keyChain = keyChain
        self.uniqueViewsPerSession = Set<String>()

        let queue = DispatchQueue(label: Keys.queueViewManagerQueue.rawValue, attributes: .concurrent)
        queue.setSpecific(key: queueKey, value: ())
        self.syncQueue = queue

        if let viewName = keyChain?.readStringFromKeychain(service: Keys.service.rawValue, key: Keys.view.rawValue) {
            self.prevViewName = viewName
        }
        // CX-44687: only restore view_number when BOTH discriminators agree the
        // keychain entry came from this same process instance — PID alone can
        // yield a false positive after PID recycling (iOS reuses low PIDs after
        // reboot), so we pair it with a per-process UUID that cannot collide.
        // Ordering note: stored-property initializers run before CoralogixRum.init's
        // body, so SessionMetadata has not yet written its identity record to the
        // keychain when we read it here. On a fresh cold launch the keychain still
        // holds the OLD process's identity, neither field matches, and we correctly
        // skip the restore (sessionEndedCallback does NOT fire on first-init: see
        // SessionManager.fireRotationCallbacks gating on priorExisted).
        let currentPid = String(getpid())
        let currentBootUUID = Global.processBootUUID
        let storedPid = keyChain?.readStringFromKeychain(service: Keys.service.rawValue,
                                                          key: Keys.pid.rawValue)
        let storedBootUUID = keyChain?.readStringFromKeychain(service: Keys.service.rawValue,
                                                                key: Keys.bootUUID.rawValue)
        if storedPid == currentPid,
           storedBootUUID == currentBootUUID,
           let persisted = keyChain?.readStringFromKeychain(service: Keys.service.rawValue,
                                                             key: Keys.storedViewNumber.rawValue),
           let value = Int(persisted) {
            self.viewNumber = value
        }
    }
    
    public func isUniqueView(name: String) -> Bool {
        return syncSafe {
            !uniqueViewsPerSession.contains(name)
        }
    }
    
    public func getUniqueViewCount() -> Int {
        return syncSafe {
            uniqueViewsPerSession.count
        }
    }
    
    public func set(cxView: CXView?) {
        syncQueue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }

            if let view = cxView {
                if self.visibleView?.identity == view.identity {
                    return
                }

                if view.state == .notifyOnAppear {
                    if self.isUniqueView(name: view.identity) {
                        self.uniqueViewsPerSession.insert(view.identity)
                    }
                    // CX-44687: every name-differing appearance is a navigation step.
                    // First-ever: nil → 0. Subsequent: previous + 1. Revisits count
                    // as new steps per spec (A→B→C→A ⇒ 0,1,2,3).
                    self.viewNumber = (self.viewNumber ?? -1) + 1
                    self.persistViewNumber()
                }

                self.keyChain?.writeStringToKeychain(service: Keys.service.rawValue,
                                                     key: Keys.view.rawValue,
                                                     value: view.name)
            }
            self.visibleView = cxView
        }
    }

    /// CX-44687: returns the current sequence index, or nil if no view has appeared yet
    /// (events fired before the first view must omit `view_number`).
    public func getViewNumber() -> Int? {
        return syncSafe { self.viewNumber }
    }

    /// Active view name, or nil when none — unlike `getDictionary()`'s `""` sentinel.
    var currentViewName: String? {
        return currentView.name
    }

    /// Active view name and number, read in one step so both describe the same navigation.
    var currentView: (name: String?, number: Int?) {
        return syncSafe {
            guard let name = self.visibleView?.name, !name.isEmpty else { return (nil, self.viewNumber) }
            return (name, self.viewNumber)
        }
    }

    // CX-44687: nil → delete the keychain entry, non-nil → write the value. Avoids
    // the empty-string-as-nil sentinel that would (a) collide with a future presence-
    // check caller and (b) leave stale data if the protocol impl ever no-ops on
    // empty-string writes. PRECONDITION: caller holds the syncQueue barrier (true
    // for set/reset/shutdown — all three execute inside a .barrier block).
    private func persistViewNumber() {
        if let viewNumber = self.viewNumber {
            self.keyChain?.writeStringToKeychain(service: Keys.service.rawValue,
                                                 key: Keys.storedViewNumber.rawValue,
                                                 value: String(viewNumber))
        } else {
            self.keyChain?.deleteFromKeychain(service: Keys.service.rawValue,
                                              key: Keys.storedViewNumber.rawValue)
        }
    }
    
    func getDictionary() -> [String: Any] {
        return syncSafe {
            guard let visibleView = self.visibleView else {
                return [Keys.view.rawValue: Keys.undefined.rawValue]
            }
            return [Keys.view.rawValue: visibleView.name]
        }
    }
    
    /// The restored previous view may have been stored by an SDK from before URL masking, as a
    /// route with its query. Masked here, once the customer's options are known.
    func applyUrlMasking(_ options: UrlMaskingOptions) {
        syncQueue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }
            let masker = UrlMasker.Masker(options)
            self.prevViewName = self.prevViewName.map { masker.maskViewName($0) }
        }
    }

    func getPrevDictionary() -> [String: Any] {
        return syncSafe {
            guard let prevViewName = self.prevViewName else {
                return [String: Any]()
            }
            return [Keys.view.rawValue: prevViewName]
        }
    }
    
    func reset() {
        syncQueue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }

            self.uniqueViewsPerSession.removeAll()
            if let currentView = self.visibleView {
                self.uniqueViewsPerSession.insert(currentView.identity)
                // CX-44687: the current view is view #0 of the new session.
                self.viewNumber = 0
            } else {
                self.viewNumber = nil
            }
            self.persistViewNumber()
        }
    }

    func shutdown() {
        // Sync: the delete must finish under the caller's lifecycle lock, before a next SDK saves its number.
        syncQueue.sync(flags: .barrier) { [weak self] in
            guard let self = self else { return }

            self.visibleView = nil
            self.prevViewName = nil
            self.uniqueViewsPerSession.removeAll()
            self.viewNumber = nil
            self.persistViewNumber()
        }
    }
    
    deinit {
        // ViewManager deallocated
    }
    
    func syncSafe<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return block()
        } else {
            return syncQueue.sync {
                block()
            }
        }
    }
}
