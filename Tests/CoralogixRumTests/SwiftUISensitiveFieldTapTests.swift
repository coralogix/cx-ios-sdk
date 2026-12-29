//
//  SwiftUISensitiveFieldTapTests.swift
//  CoralogixRumTests
//

import XCTest
import SwiftUI
import UIKit
import CoralogixInternal
@testable import Coralogix

/// A tap on a SwiftUI password or card-number field must report `***` and `is_masked_element`,
/// as a UIKit one does.
///
/// The SDK reads the tapped view from `touch.view`, which UIKit resolves by hit-testing. Under a
/// SwiftUI hosting view, whether that lands on a view carrying `isSecureTextEntry` or
/// `textContentType` depends on how SwiftUI backs its fields. These tests host the field in a
/// window, hit-test where the field is drawn, and run the SDK's extractor on the result — so they
/// fail if SwiftUI stops backing its fields with a `UITextField` the SDK can read.
final class SwiftUISensitiveFieldTapTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    /// Hosts `field`, hit-tests the centre of where it is drawn, and returns that view.
    private func tappedView<V: View>(_ field: V, file: StaticString = #filePath, line: UInt = #line) throws -> UIView {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let hosting = UIHostingController(rootView: field.frame(width: 300, height: 44))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        self.window = window

        // SwiftUI embeds the UIKit field in a platform-view host once it lays out.
        var fieldHost: UIView?
        let deadline = Date().addingTimeInterval(2.0)
        while fieldHost == nil && Date() < deadline {
            hosting.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            fieldHost = Self.platformViewHost(in: hosting.view)
        }
        let host = try XCTUnwrap(fieldHost, "SwiftUI did not host the field in a platform view", file: file, line: line)

        let centre = host.convert(CGPoint(x: host.bounds.midX, y: host.bounds.midY), to: window)
        return try XCTUnwrap(window.hitTest(centre, with: nil), "Nothing at the field's centre", file: file, line: line)
    }

    private static func platformViewHost(in view: UIView) -> UIView? {
        if String(describing: type(of: view)).contains("PlatformViewHost") { return view }
        for subview in view.subviews {
            if let host = platformViewHost(in: subview) { return host }
        }
        return nil
    }

    private func tapData(on view: UIView) -> [String: Any] {
        TapDataExtractor.extract(
            from: TouchEvent(view: view, location: .zero, eventType: .click, scrollDirection: nil),
            shouldSendText: { _, _ in true }
        )
    }

    func testSecureFieldTapReportsMaskedText() throws {
        let view = try tappedView(SecureField("Password", text: .constant("hunter2")))

        XCTAssertTrue(view is UITextField, "Expected the tap to land on a UITextField, got \(type(of: view))")
        let data = tapData(on: view)
        XCTAssertEqual(data[Keys.targetElementInnerText.rawValue] as? String, Keys.maskedInnerText.rawValue)
        XCTAssertEqual(data[Keys.isMaskedElement.rawValue] as? Bool, true)
    }

    func testCardNumberTextFieldTapReportsMaskedText() throws {
        let view = try tappedView(
            TextField("Card number", text: .constant("4111 1111 1111 1111"))
                .textContentType(.creditCardNumber)
        )

        XCTAssertTrue(view is UITextField, "Expected the tap to land on a UITextField, got \(type(of: view))")
        let data = tapData(on: view)
        XCTAssertEqual(data[Keys.targetElementInnerText.rawValue] as? String, Keys.maskedInnerText.rawValue)
        XCTAssertEqual(data[Keys.isMaskedElement.rawValue] as? Bool, true)
    }

    /// The control: the same hosting path reports an ordinary field's text, so the two tests above
    /// are redacting because of the field, not because a SwiftUI tap reports nothing.
    func testPlainTextFieldTapReportsItsText() throws {
        let view = try tappedView(TextField("Name", text: .constant("Jane")))

        let data = tapData(on: view)
        XCTAssertEqual(data[Keys.targetElementInnerText.rawValue] as? String, "Jane")
        XCTAssertEqual(data[Keys.isMaskedElement.rawValue] as? Bool, false)
    }
}
