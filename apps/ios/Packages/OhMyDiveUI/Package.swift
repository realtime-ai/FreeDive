// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OhMyDiveUI",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "OhMyDiveUI", targets: ["OhMyDiveUI"]),
        .executable(name: "OhMyDivePreview", targets: ["OhMyDivePreview"])
    ],
    dependencies: [
        .package(path: "../OhMyDiveCore")
    ],
    targets: [
        .target(
            name: "OhMyDiveUI",
            dependencies: ["OhMyDiveCore"],
            path: "Sources/OhMyDiveUI",
            resources: [
                .process("Resources")
            ]
        ),
        .executableTarget(
            name: "OhMyDivePreview",
            dependencies: ["OhMyDiveCore", "OhMyDiveUI"],
            path: "Sources/OhMyDivePreview"
        )
    ]
)
