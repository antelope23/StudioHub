// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioDSPCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioDSPCore", targets: ["StudioDSPCore"]),
    ],
    targets: [
        .target(name: "StudioDSPCore"),
        .testTarget(name: "StudioDSPCoreTests", dependencies: ["StudioDSPCore"]),
    ]
)
