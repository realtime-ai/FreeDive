// swift-tools-version: 6.0
import Foundation
import PackageDescription

// This opt-in fixture tests the mobile package without adding a sibling-repo
// requirement to the macOS app or to the distributable LiveHarness library.
let mobilePath = ProcessInfo.processInfo.environment["OHMYDIVE_IOS_CORE_PATH"]
    ?? "../../../OhMyDive-iOS/Packages/OhMyDiveCore"
let package = Package(
    name: "AppleInterop",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(path: "../../Packages/LiveHarness"),
        .package(name: "OhMyDiveCore", path: mobilePath)
    ],
    targets: [.testTarget(name: "AppleInteropTests", dependencies: ["LiveHarness", "OhMyDiveCore"])]
)
