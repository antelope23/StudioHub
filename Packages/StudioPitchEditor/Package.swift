// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioPitchEditor",
    platforms: [.macOS(.v15)],
    products: [.library(name: "StudioPitchEditor", targets: ["StudioPitchEditor"])],
    targets: [
        .target(name: "StudioPitchEditor"),
        .testTarget(name: "StudioPitchEditorTests", dependencies: ["StudioPitchEditor"]),
    ]
)
