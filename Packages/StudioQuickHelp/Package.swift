// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioQuickHelp",
    platforms: [.macOS(.v15)],
    products: [.library(name: "StudioQuickHelp", targets: ["StudioQuickHelp"])],
    targets: [
        .target(name: "StudioQuickHelp"),
        .testTarget(name: "StudioQuickHelpTests", dependencies: ["StudioQuickHelp"]),
    ]
)
