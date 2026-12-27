// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SkyDive",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../packages/LiveHarness")],
    targets: [
        .target(name: "DiveCore", dependencies: ["LiveHarness"]),
        .executableTarget(name: "SkyDive", dependencies: ["DiveCore", "LiveHarness"]),
        .testTarget(name: "DiveCoreTests", dependencies: ["DiveCore", "LiveHarness"])
    ]
)
