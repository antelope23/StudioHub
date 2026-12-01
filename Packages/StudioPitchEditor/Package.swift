// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioPitchEditor",
    platforms: [.macOS(.v15)],
    products: [.library(name: "StudioPitchEditor", targets: ["StudioPitchEditor"])],
    dependencies: [
        .package(path: "../StudioAudioCapture"),
        .package(path: "../StudioMLBridge"),
        .package(path: "../StudioQuickHelp"),
        .package(path: "../StudioVocalDSP"),
    ],
    targets: [
        .target(name: "StudioPitchEditor", dependencies: [
            .product(name: "StudioAudioCapture", package: "StudioAudioCapture"),
            .product(name: "StudioMLBridge", package: "StudioMLBridge"),
            .product(name: "StudioQuickHelp", package: "StudioQuickHelp"),
            .product(name: "StudioVocalDSP", package: "StudioVocalDSP"),
        ]),
        .testTarget(name: "StudioPitchEditorTests", dependencies: ["StudioPitchEditor"]),
    ]
)
