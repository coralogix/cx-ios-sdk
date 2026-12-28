//
//  AppStateManager.swift
//  Coralogix
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(CoralogixBootstrap)
// SPM builds the bootstrap as its own module; under CocoaPods it is part of this pod.
import CoralogixBootstrap
#endif

/// The app's foreground state, cached so a span made on any thread can freeze it at creation:
/// `UIApplication.applicationState` may only be read on the main thread.
///
/// nil while the state is not known, so an event made then leaves the flag out rather than
/// guessing. `inactive` counts as foreground: the app is on screen, as during launch or under
/// Control Center.
final class AppStateManager {
    /// Where a launch that has not opened yet came from, as far as the process's task role tells.
    enum OpeningLaunch {
        case notOpening
        case user
        case system
        case undetermined
    }

    /// Where the state comes from until the first transition tells it.
    struct Readers {
        /// The application's own state. Main thread only.
        var liveState: () -> Bool? = AppStateManager.readLiveState
        /// The state as any thread can read it, for an SDK initialized off the main thread.
        var lastKnownState: () -> Bool? = AppStateManager.lastKnownState
        /// Whether there is a `UIApplication` to read. Main thread only.
        var hasApplication: () -> Bool = { CRXLaunchRecorder.hasApplication }
        /// The state as the process's start tells it, from any thread.
        var launchState: () -> Bool? = AppStateManager.launchState
    }

    private static let sceneManifestKey = "UIApplicationSceneManifest"

    private let lock = NSLock()
    private var _isForeground: Bool?
    private var _onChange: (() -> Void)?
    private var isTracking = true
    private var hasSeenTransition = false
    private let lastKnownState: () -> Bool?
    /// Answers for the state until the first transition, when the SDK started before
    /// `UIApplication` existed. Asked each time and not once: the system may start the process ahead
    /// of time, and the user open it only later.
    private var readLaunchState: (() -> Bool?)?

    /// Runs after every change, outside the lock, on the thread that made it.
    var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onChange }
        set { lock.lock(); defer { lock.unlock() }; _onChange = newValue }
    }

    var isForeground: Bool? {
        lock.lock(); defer { lock.unlock() }
        return _isForeground ?? readLaunchState?()
    }

    /// Off the main thread, with no state known yet, the main-thread read is scheduled.
    init(readers: Readers = Readers()) {
        lastKnownState = readers.lastKnownState
        if Thread.isMainThread {
            if readers.hasApplication() {
                fill(readers.liveState())
            } else {
                readLaunchState = readers.launchState
            }
        } else if let known = readers.lastKnownState() {
            fill(known)
        } else {
            DispatchQueue.main.async { [weak self] in self?.fill(readers.liveState()) }
        }
    }

    /// Call once the observers can reach this object. An SDK that starts off the main thread
    /// registers them first, so a transition in between reaches no one. One that did arrive is
    /// kept: a scene changes before the notification `lastKnownState` follows.
    func catchUp() {
        guard !Thread.isMainThread else { return }
        update { current in hasSeenTransition ? current : lastKnownState() ?? current }
    }

    func enterForeground() {
        transition(toForeground: true)
    }

    func enterBackground() {
        transition(toForeground: false)
    }

    /// Nothing tracks the state after `shutdown()`, so the last one seen says nothing about a crash
    /// that comes later. For good: a transition already on its way when `shutdown()` ran on another
    /// thread must not bring a state back.
    func forget() {
        lock.lock()
        isTracking = false
        _isForeground = nil
        readLaunchState = nil
        let onChange = _onChange
        lock.unlock()
        onChange?()
    }

    /// In an app with scenes UIKit reports `.background` while the launch is opening, whoever
    /// started it: only a launch the user started is the foreground then, and one nothing can tell
    /// apart stays unknown. Any other `.background` is real.
    static func isForegroundState(_ state: UIApplication.State, opening: OpeningLaunch) -> Bool? {
        guard state == .background else { return true }
        switch opening {
        case .user: return true
        case .undetermined: return nil
        case .notOpening, .system: return false
        }
    }

    /// A scene that is still connecting may be about to show, so it does not count as background.
    static func isInBackground(sceneStates: [UIScene.ActivationState]) -> Bool {
        sceneStates.allSatisfy { $0 == .background }
    }

    /// Main thread only.
    static func readLiveState() -> Bool? {
        isForegroundState(UIApplication.shared.applicationState, opening: openingLaunch())
    }

    /// While nothing is on screen yet, whoever started the process is all there is to go by.
    static func launchState() -> Bool? {
        isForegroundState(.background, opening: launchedBy())
    }

    static func lastKnownState() -> Bool? {
        CRXLaunchRecorder.lastKnownForeground?.boolValue
    }

    /// An app without scenes reports a user launch as `.inactive`, so its `.background` is real.
    static func openingLaunch() -> OpeningLaunch {
        guard Bundle.main.object(forInfoDictionaryKey: sceneManifestKey) != nil,
              !CRXLaunchRecorder.hasRecordedFirstActivation,
              !CRXLaunchRecorder.launchWasInterrupted else { return .notOpening }
        return launchedBy()
    }

    private static func launchedBy() -> OpeningLaunch {
        guard let role = CRXLaunchRecorder.currentTaskRole?.intValue else { return .undetermined }
        if CRXLaunchRecorder.isSystemStartTaskRole(role) { return .system }
        if CRXLaunchRecorder.isUserStartTaskRole(role) { return .user }
        return .undetermined
    }

    /// Only fills an unknown state: a transition that arrived first already knows better.
    private func fill(_ initial: Bool?) {
        guard let initial else { return }
        update { current in current ?? initial }
    }

    private func transition(toForeground isForeground: Bool) {
        update { _ in
            hasSeenTransition = true
            return isForeground
        }
    }

    /// `next` runs under the lock.
    private func update(_ next: (Bool?) -> Bool?) {
        lock.lock()
        let previous = _isForeground
        if isTracking { _isForeground = next(previous) }
        let changed = _isForeground != previous
        let onChange = _onChange
        lock.unlock()
        guard changed else { return }
        onChange?()
    }
}
