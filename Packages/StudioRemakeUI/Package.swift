// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioRemakeUI",
    platforms: [.macOS(.v15)],
    products: [.library(name: "StudioRemakeUI", targets: ["StudioRemakeUI"])],
    dependencies: [.package(path: "../StudioMLBridge"), .package(path: "../StudioQuickHelp")],
    targets: [
        .target(name: "RemakeSynth", linkerSettings: [.linkedFramework("AVFoundation")]),
        .target(name: "StudioRemakeUI", dependencies: ["RemakeSynth", "StudioMLBridge", "StudioQuickHelp"]),
        .testTarget(
            name: "StudioRemakeUITests",
            dependencies: ["StudioRemakeUI"],
            resources: [.copy("Fixtures/remake_manifest.json")]
        ),
    ]
)
