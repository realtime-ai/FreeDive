// swift-tools-version: 6.0
import Foundation
import PackageDescription

let liveHarnessPath = ProcessInfo.processInfo.environment["OHMYDIVE_LIVE_HARNESS_PATH"]
    ?? "../../../../packages/LiveHarness"

let package = Package(
    name: "OhMyDiveCore",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "OhMyDiveCore", targets: ["OhMyDiveCore"])
    ],
    dependencies: [
        .package(name: "LiveHarness", path: liveHarnessPath)
    ],
    targets: [
        .target(
            name: "OhMyDiveCore",
            dependencies: [
                .product(name: "LiveHarness", package: "LiveHarness")
            ],
            path: "Sources/OhMyDiveCore"
        ),
        .testTarget(
            name: "OhMyDiveCoreTests",
            dependencies: [
                "OhMyDiveCore",
                .product(name: "LiveHarness", package: "LiveHarness")
            ],
            path: "Tests/OhMyDiveCoreTests"
        )
    ]
)
