// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioMLBridge",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioMLBridge", targets: ["StudioMLBridge"]),
    ],
    targets: [
        .target(name: "StudioMLBridge"),
        .testTarget(name: "StudioMLBridgeTests", dependencies: ["StudioMLBridge"]),
    ]
)
