//
//  SwiftUIViewModifier.swift
//
//
//  Created by Coralogix DEV TEAM on 15/05/2024.
//

#if canImport(SwiftUI)
import SwiftUI

public struct CXViewModifier: SwiftUI.ViewModifier {
    let name: String
    
    public func body(content: Content) -> some View {
        content.onAppear {
            let cxView = CXView(state: .notifyOnAppear, name: name)
            NotificationCenter.default.post(name: .cxRumNotification, object: cxView)
        }
        .onDisappear {
            let cxView = CXView(state: .notifyOnDisappear, name: name)
            NotificationCenter.default.post(name: .cxRumNotification, object: cxView)
        }
    }
}

public struct CxMaskView: UIViewRepresentable {
    public func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.cxMask = true // from your existing UIKit extension
        view.backgroundColor = .clear
        return view
    }
    
    public func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Where the content of a `.cxMask()` starts and ends. The mask is a sibling of the content it covers, so session replay
/// needs both ends to tell which content is masked when some of it is drawn outside the mask's frame.
/// Only the end carries `cxMask`, so tap redaction sees one mask, as before.
final class CxMaskBoundView: UIView {
    /// True at the start, false at the end. Session replay reads it by name: the mask tag (`RumBus.maskTag`) + "Start".
    @objc let cxMaskStart: Bool

    init(start: Bool) {
        cxMaskStart = start
        super.init(frame: .zero)
        cxMask = !start
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { nil }
}

struct CxMaskBound: UIViewRepresentable {
    let start: Bool

    func makeUIView(context: Context) -> CxMaskBoundView { CxMaskBoundView(start: start) }

    func updateUIView(_ uiView: CxMaskBoundView, context: Context) {}
}

public extension SwiftUI.View {
    func trackCXView(name: String) -> some View {
        return modifier(CXViewModifier(name: name))
    }
    
    func cxMask() -> some View {
        self.background(CxMaskBound(start: true).allowsHitTesting(false))
            .overlay(CxMaskBound(start: false).allowsHitTesting(false))
    }
}

#endif
