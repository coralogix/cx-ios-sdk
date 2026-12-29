//
//  KeptPublicGettersTests.swift
//  Coralogix-Rum-Tests
//
//  Compile guard: the session id is the one session getter customers keep (it is in the README).
//  This file imports the module WITHOUT `@testable`, so it stops compiling if `getSessionId`
//  loses `public` or changes its type. The other session getters are removed in 3.0.0; that is
//  pinned by `RemovedPublicSurfaceTests`.
//

import XCTest
import Foundation
import Coralogix

final class KeptPublicGettersTests: XCTestCase {

    func testGetSessionId_isPublicWithItsType() {
        let rum: CoralogixRum? = nil
        let sessionId: String?? = rum.map { $0.getSessionId }
        XCTAssertNil(sessionId, "compile guard: the line above must type-check through a plain import")
    }
}
