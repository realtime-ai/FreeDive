// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "LiveHarness",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "LiveHarness", targets: ["LiveHarness"])],
    targets: [
        .target(name: "LiveHarness"),
        .testTarget(name: "LiveHarnessTests", dependencies: ["LiveHarness"])
    ]
)
