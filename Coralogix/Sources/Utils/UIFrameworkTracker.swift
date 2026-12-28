//
//  UIFrameworkTracker.swift
//  Coralogix
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The UI framework of the screen now showing, cached so a span made on any thread can freeze it at
/// creation: the view controller hierarchy may only be read on the main thread.
///
/// nil until the first screen appears, so an earlier event leaves the field out rather than guessing.
final class UIFrameworkTracker {
    enum Framework: String {
        case swiftUI = "swiftui"
        case uiKit = "uikit"
    }

    static let shared = UIFrameworkTracker()

    private let lock = NSLock()
    private var _current: Framework?

    var current: Framework? {
        lock.lock(); defer { lock.unlock() }
        return _current
    }

    /// Call on the main thread when a view controller appears.
    func screenDidAppear(in window: UIWindow?) {
        guard Thread.isMainThread, let root = window?.rootViewController else { return }
        set(Self.containsHostingController(Self.topController(from: root)) ? .swiftUI : .uiKit)
    }

    /// Reads the screen already showing when the SDK starts, whose appearance came before it could
    /// be seen. Without one on screen yet, the first appearance sets the value.
    func sdkDidStart() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.sdkDidStart() }
            return
        }
        let windows = UIApplication.shared.connectedScenes
            .filter { $0.activationState != .background && $0.activationState != .unattached }
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        readScreenAlreadyShowing(in: windows.first { $0.isKeyWindow })
    }

    func readScreenAlreadyShowing(in window: UIWindow?) {
        guard current == nil, let window, !window.isHidden,
              window.rootViewController?.viewIfLoaded?.window != nil else { return }
        screenDidAppear(in: window)
    }

    func reset() { set(nil) }

    private func set(_ framework: Framework?) {
        lock.lock(); defer { lock.unlock() }
        _current = framework
    }

    /// The controller presented on top. An alert is skipped: SwiftUI shows its alerts through
    /// `UIAlertController`, and the screen is still the one underneath.
    private static func topController(from root: UIViewController) -> UIViewController {
        var top = root
        while let presented = top.presentedViewController,
              !presented.isBeingDismissed, !(presented is UIAlertController) {
            top = presented
        }
        return top
    }

    /// Looks for hosting controllers rather than hosting views: UIKit's own bars and keyboard can
    /// contain SwiftUI views in an app that has none.
    private static func containsHostingController(_ controller: UIViewController) -> Bool {
        if isHostingController(controller) { return true }
        return controller.children.contains { $0.viewIfLoaded?.window != nil && containsHostingController($0) }
    }

    /// By class name, because `UIHostingController` is generic and has no common type to test for.
    /// The superclasses are checked too: apps subclass it under their own names.
    private static func isHostingController(_ controller: UIViewController) -> Bool {
        var cls: AnyClass? = type(of: controller)
        while let current = cls, current != UIViewController.self {
            if NSStringFromClass(current).contains("UIHostingController") { return true }
            cls = class_getSuperclass(current)
        }
        return false
    }
}
