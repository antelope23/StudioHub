// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioCampTools",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioCampTools", targets: ["StudioCampTools"]),
    ],
    targets: [
        .target(name: "StudioCampTools", resources: [.copy("Resources/Teleprompter.html")]),
        .testTarget(name: "StudioCampToolsTests", dependencies: ["StudioCampTools"]),
    ]
)
