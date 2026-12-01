// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioMLBridge",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioMLBridge", targets: ["StudioMLBridge"]),
    ],
    dependencies: [.package(path: "../StudioQuickHelp")],
    targets: [
        .target(name: "StudioMLBridge", dependencies: [.product(name: "StudioQuickHelp", package: "StudioQuickHelp")]),
        .testTarget(name: "StudioMLBridgeTests", dependencies: ["StudioMLBridge"]),
    ]
)
