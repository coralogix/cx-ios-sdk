//
//  SpmOnlyDistributionTests.swift
//  Coralogix-Rum-Tests
//
//  From 3.0.0 the SDK ships through Swift Package Manager only: CocoaPods trunk turns read-only,
//  so the podspec, the lint/push scripts and the CI jobs that lint or publish pods are gone, and
//  the README installs with SPM. The demo apps may still use CocoaPods for their own third-party
//  libraries; that is not how the SDK is distributed.
//

import XCTest
@testable import Coralogix

final class SpmOnlyDistributionTests: XCTestCase {

    private var root: URL { RemovedPublicSurfaceTests.repoRoot }

    func testNoPodspecAtTheRepoRoot() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(files.contains("Package.swift"), "fixture: this is the repo root")
        XCTAssertEqual(files.filter { $0.hasSuffix(".podspec") || $0.hasSuffix(".podspec.json") }, [])
    }

    func testPodLintAndPublishTooling_isGone() {
        let gone = [
            "lint_and_push_cocoapods.sh",
            "verify_podspec_versions.sh",
            ".github/workflows/publish-pods.yml",
            ".github/workflows/ci-podspec-lint.yml",
            ".github/COCOAPODS_TRUNK_SETUP.md",
        ]
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".github/workflows/ci.yml").path),
                      "fixture: the CI entry point is where it was")
        let left = gone.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
        XCTAssertEqual(left, [])
    }

    func testCiEntryPoint_runsNoPodspecLint() throws {
        let ci = try String(contentsOf: root.appendingPathComponent(".github/workflows/ci.yml"), encoding: .utf8)
        XCTAssertTrue(ci.contains("component-unit"), "fixture: the unit-test job is still wired")
        XCTAssertFalse(ci.contains("podspec"), "ci.yml still wires a podspec job")
    }

    func testReadme_installsWithSwiftPackageManagerOnly() throws {
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertTrue(readme.contains("### Swift Package Manager"), "the SPM install section stays")
        XCTAssertFalse(readme.contains("pod 'Coralogix'"), "no CocoaPods install line")
        XCTAssertFalse(readme.contains("### CocoaPods"), "no CocoaPods install section")
        XCTAssertFalse(readme.contains("Swift Package Manager and CocoaPods"), "the intro names SPM only")
        XCTAssertFalse(readme.contains("Swift Package Manager or CocoaPods"), "the install intro names SPM only")
    }

    /// The SDK reports its own version; with no podspec, the changelog's newest entry is the release it names.
    func testSdkVersionConstant_matchesTheNewestChangelogEntry() throws {
        let changelog = try String(contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: #"^## \[(\d+\.\d+\.\d+)\]"#, options: .anchorsMatchLines)
        let range = NSRange(changelog.startIndex..., in: changelog)
        let match = try XCTUnwrap(pattern.firstMatch(in: changelog, range: range), "no version entry in CHANGELOG.md")
        let version = try XCTUnwrap(Range(match.range(at: 1), in: changelog).map { String(changelog[$0]) })

        XCTAssertEqual(Global.sdk.rawValue, version)
    }
}
