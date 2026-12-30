//
//  SwiftUIMaskBoundsTests.swift
//  CoralogixRumTests
//

import XCTest
import SwiftUI
import UIKit
@_spi(RumBus) @testable import Coralogix

private struct HostedButton: UIViewRepresentable {
    func makeUIView(context: Context) -> UIButton { UIButton(type: .system) }
    func updateUIView(_ uiView: UIButton, context: Context) {}
}

/// SwiftUI `.cxMask()` marks where the masked content starts and ends, for session replay, and is still exactly one mask
/// for tap redaction. Session replay reads the marks by name through the Objective-C runtime, so the names are a contract.
final class SwiftUIMaskBoundsTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    private func host<V: View>(_ view: V) throws -> UIView {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        self.window = window
        let deadline = Date().addingTimeInterval(2.0)
        while bounds(in: window).filter({ !$0.bounds.isEmpty }).count < 2 && Date() < deadline {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return window
    }

    /// Every view that answers to the contract's name, in tree order.
    private func bounds(in view: UIView) -> [UIView] {
        let own = view.responds(to: NSSelectorFromString(RumBus.maskTag + "Start")) ? [view] : []
        return own + view.subviews.flatMap { bounds(in: $0) }
    }

    private func isStart(_ view: UIView) -> Bool? { view.value(forKey: RumBus.maskTag + "Start") as? Bool }

    func testCxMaskMarksItsStartAndEndByName() throws {
        let window = try host(Text("4242").cxMask())
        let bounds = bounds(in: window)

        XCTAssertEqual(bounds.compactMap(isStart), [true, false], "the start is behind the content, the end over it")
        let frames = bounds.map { $0.convert($0.bounds, to: window) }
        XCTAssertEqual(frames.first, frames.last, "both cover the masked view's frame")
        XCTAssertFalse(try XCTUnwrap(frames.first).isEmpty)
    }

    func testOnlyTheEndIsAMask_soTapRedactionSeesOne() throws {
        let window = try host(Text("4242").cxMask())
        let bounds = bounds(in: window)

        XCTAssertEqual(bounds.map(\.cxMask), bounds.map { isStart($0) == false })
        XCTAssertEqual(window.collectCxMaskRects(in: window).count, 1)
    }

    /// The mask spans the empty middle of a masked row; a button behind it must still get the tap.
    func testTheMaskTakesNoTapFromWhatIsBehindIt() throws {
        let window = try host(ZStack {
            HostedButton().frame(width: 300, height: 100)
            HStack { Text("4242"); Spacer(); Text("4242") }.frame(width: 300, height: 100).cxMask()
        })
        let mask = try XCTUnwrap(bounds(in: window).first)
        let centre = mask.convert(CGPoint(x: mask.bounds.midX, y: mask.bounds.midY), to: window)

        XCTAssertTrue(window.hitTest(centre, with: nil) is UIButton)
    }

    func testAPlainViewIsNoBound() {
        XCTAssertFalse(UIView().responds(to: NSSelectorFromString(RumBus.maskTag + "Start")))
    }
}
