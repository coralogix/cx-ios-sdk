//
//  SceneDelegateHook.swift
//  Coralogix
//

import Foundation
import ObjectiveC.runtime
#if canImport(UIKit)
import UIKit
#endif

extension Notification.Name {
    /// Posted right before the app's scene delegate handles the same change.
    static let cxSceneWillEnterForeground = Notification.Name("cxSceneWillEnterForeground")
    static let cxSceneDidEnterBackground = Notification.Name("cxSceneDidEnterBackground")
}

/// Announces that a scene enters the foreground or the background before the app's own scene
/// delegate hears of it.
///
/// UIKit calls the delegate first and posts its notifications only then, and when the app returns
/// nothing public has changed by that call. Without this, a log, a request or a crash in
/// `sceneWillEnterForeground` reports the state the app has just left. An app without scenes needs
/// no hook: UIKit posts the scene notifications before it calls the app delegate.
///
/// Not `SwizzleUtils`: it exchanges a method with one the class already has, and these are classes
/// of the app, which have none of ours.
enum SceneDelegateHook {
    private typealias Handler = @convention(c) (AnyObject, Selector, AnyObject?) -> Void

    private static let lock = NSLock()
    /// By implementation and not by class: a subclass that inherits the handler shares it.
    private static var hookedMethods: Set<OpaquePointer> = []

    /// The hook stays for the life of the process, as every swizzle of the SDK does. It only posts
    /// a notification, so it does nothing once the SDK has stopped observing.
    static func install(on delegate: AnyObject) {
        guard let delegateClass: AnyClass = object_getClass(delegate) else { return }
        announce(.cxSceneWillEnterForeground,
                 before: #selector(UISceneDelegate.sceneWillEnterForeground(_:)), of: delegateClass)
        announce(.cxSceneDidEnterBackground,
                 before: #selector(UISceneDelegate.sceneDidEnterBackground(_:)), of: delegateClass)
    }

    /// For a test that put the original implementations back.
    static func forgetHookedMethodsForTesting() {
        lock.lock()
        defer { lock.unlock() }
        hookedMethods.removeAll()
    }

    private static func announce(_ name: Notification.Name, before selector: Selector, of delegateClass: AnyClass) {
        // Never added to a class without it: UIKit would start calling a handler the app does not
        // have. A delegate that forwards its messages has none either, and gets the notifications.
        guard let method = class_getInstanceMethod(delegateClass, selector) else { return }

        lock.lock()
        defer { lock.unlock() }
        guard hookedMethods.insert(method).inserted else { return }

        let original = unsafeBitCast(method_getImplementation(method), to: Handler.self)
        let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { delegate, scene in
            NotificationCenter.default.post(name: name, object: scene)
            original(delegate, selector, scene)
        }
        method_setImplementation(method, imp_implementationWithBlock(hook))
    }
}
