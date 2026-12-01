// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioRemakeUI",
    platforms: [.macOS(.v14)],
    products: [.library(name: "StudioRemakeUI", targets: ["StudioRemakeUI"])],
    targets: [
        .target(name: "RemakeSynth", linkerSettings: [.linkedFramework("AVFoundation")]),
        .target(name: "StudioRemakeUI", dependencies: ["RemakeSynth"]),
        .testTarget(
            name: "StudioRemakeUITests",
            dependencies: ["StudioRemakeUI"],
            resources: [.copy("Fixtures/remake_manifest.json")]
        ),
    ]
)
