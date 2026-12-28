//
//  LifeCycleInstrumentation.swift
//
//
//  Created by Coralogix Dev TEAM on 29/09/2024.
//

#if canImport(UIKit)
import UIKit
#endif
import CoralogixInternal

extension CoralogixRum {
    public func initializeLifeCycleInstrumentation() {
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidFinishLaunching),
                                               name: UIApplication.didFinishLaunchingNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appWillTerminateNotification),
                                               name: UIApplication.willTerminateNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidReceiveMemoryWarningNotification),
                                               name: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil)
    }
    
    @objc private func appDidFinishLaunching(notification: Notification) {
        self.makeSpan(type: .type, value: .appDidFinishLaunching)
    }
    
    /// Registers the observers that track the app's state and flush before suspension. Always
    /// active, unlike the life-cycle events above.
    ///
    /// Every event carries the app's state, whatever is instrumented. Delivery is not telemetry
    /// either: buffered spans have to reach the exporter before the app suspends whatever the
    /// sampling roll decided — otherwise a sampled-out session drops exactly the events
    /// `excludeFromSampling` exists to guarantee, whether or not `lifecycle` is among them. Emitting
    /// the life-cycle *events* stays gated; tracking the state and getting the batch out do not.
    ///
    /// Each notification has one observer that does its steps in order: the state changes first so
    /// the life-cycle event reports it, and the background event is itself included in the flush it
    /// triggers. Two observers on the same notification would fire in an unspecified order.
    /// Becoming active also marks the foreground, so a first read that could not tell is corrected
    /// as soon as the app is on screen.
    ///
    /// The scene notifications come before the application ones, and `SceneDelegateHook` announces
    /// the same changes earlier still, so the app's own handlers already run in the new state.
    internal func initializeAppStateObservers() {
        for name in [Notification.Name.cxSceneWillEnterForeground,
                     UIScene.willEnterForegroundNotification,
                     UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(willEnterForeground), name: name, object: nil)
        }
        for name in [Notification.Name.cxSceneDidEnterBackground, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(sceneDidEnterBackground), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(sceneWillConnect),
                                               name: UIScene.willConnectNotification,
                                               object: nil)
        self.hookConnectedScenes()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidBecomeActiveNotification),
                                               name: UIApplication.didBecomeActiveNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidEnterBackgroundNotification),
                                               name: UIApplication.didEnterBackgroundNotification,
                                               object: nil)
    }

    /// The scenes that connected before the SDK started, as when React Native or Flutter starts it.
    private func hookConnectedScenes() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.hookConnectedScenes() }
            return
        }
        UIApplication.shared.connectedScenes.compactMap(\.delegate).forEach(SceneDelegateHook.install(on:))
    }

    @objc private func sceneWillConnect(notification: Notification) {
        guard let delegate = (notification.object as? UIScene)?.delegate else { return }
        SceneDelegateHook.install(on: delegate)
    }

    /// One window of several leaving the screen does not put the app in the background.
    @objc private func sceneDidEnterBackground(notification: Notification) {
        let states = UIApplication.shared.connectedScenes.map(\.activationState)
        guard AppStateManager.isInBackground(sceneStates: states) else { return }
        self.coralogixExporter?.getAppStateManager().enterBackground()
    }

    @objc private func willEnterForeground(notification: Notification) {
        self.coralogixExporter?.getAppStateManager().enterForeground()
    }

    @objc private func appDidBecomeActiveNotification(notification: Notification) {
        self.coralogixExporter?.getAppStateManager().enterForeground()

        if self.isInstrumentationInstalled(.lifeCycle) {
            self.makeSpan(type: .type, value: .appDidBecomeActiveNotification)
        }
    }

    @objc private func appDidEnterBackgroundNotification(notification: Notification) {
        self.coralogixExporter?.getAppStateManager().enterBackground()

        if self.isInstrumentationInstalled(.lifeCycle) {
            self.makeSpan(type: .type, value: .appDidEnterBackgroundNotification)
        }

        // Background time so the flush completes before the app is suspended.
        let task = self.backgroundTasks.begin(name: "CoralogixFlush", expiration: {})
        self.flush { task.end() }
    }
    
    @objc private func appWillTerminateNotification(notification: Notification) {
        self.makeSpan(type: .type, value: .appWillTerminateNotification)
    }
    
    @objc private func appDidReceiveMemoryWarningNotification(notification: Notification) {
        self.makeSpan(type: .type, value: .appDidReceiveMemoryWarningNotification)
    }
    
    private func makeSpan(type: Keys, value: Keys) {
        let span = makeSpan(event: .lifeCycle, source: nil, severity: .info)
        span.setAttribute(key: type.rawValue, value: value.rawValue)
        span.end()
    }
}
