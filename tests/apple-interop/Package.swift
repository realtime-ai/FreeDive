// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Cross-package contract test verifying LiveHarness <-> iOS OhMyDiveCore interop.
let mobilePath = ProcessInfo.processInfo.environment["OHMYDIVE_IOS_CORE_PATH"]
    ?? "../../apps/ios/Packages/OhMyDiveCore"
let package = Package(
    name: "AppleInterop",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(path: "../../packages/LiveHarness"),
        .package(name: "OhMyDiveCore", path: mobilePath)
    ],
    targets: [.testTarget(name: "AppleInteropTests", dependencies: ["LiveHarness", "OhMyDiveCore"])]
)
