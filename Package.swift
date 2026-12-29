// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Coralogix",
    platforms: [
        .iOS(.v13),
        .tvOS(.v14)
    ],
    products: [
        .library(name: "Coralogix", targets: ["Coralogix"]),
        .library(name: "CoralogixInternal", targets: ["CoralogixInternal"]),
        .library(name: "SessionReplay", targets: ["SessionReplay"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/microsoft/plcrashreporter",
            .upToNextMajor(from: "1.12.0")
        )
    ],
    targets: [
        .target(
            name: "CoralogixInternal",
            path: "CoralogixInternal/Sources/"
        ),
        .target(
            name: "CoralogixBootstrap",
            dependencies: [
                .product(name: "CrashReporter", package: "plcrashreporter")
            ],
            path: "CoralogixBootstrap/Sources/",
            publicHeadersPath: "include"
        ),
        .target(
            name: "Coralogix",
            dependencies: [
                .target(name: "CoralogixInternal"),
                .target(name: "CoralogixBootstrap"),
                .product(name: "CrashReporter", package: "plcrashreporter")
            ],
            path: "Coralogix/Sources/",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .target(
            name: "SessionReplay",
            dependencies: [
                .target(name: "CoralogixInternal")
            ],
            path: "SessionReplay/Sources/",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "CoralogixRumTests",
            dependencies: ["Coralogix", "CoralogixBootstrap"],
            path: "Tests/CoralogixRumTests/",
            // Golden files read through #filePath, not bundled: CocoaPods' test_spec has no resources.
            exclude: ["WireSnapshots"]
        ),
        .testTarget(
            name: "CoralogixInternalTests",
            dependencies: ["CoralogixInternal"],
            path: "Tests/CoralogixInternalTests/"
        ),
        .testTarget(
            name: "SessionReplayTests",
            dependencies: ["SessionReplay"],
            path: "Tests/SessionReplayTests",
            resources: [
                .process("Resources")
            ]
        )
    ]
)
