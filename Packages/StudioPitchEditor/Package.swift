// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioPitchEditor",
    platforms: [.macOS(.v15)],
    products: [.library(name: "StudioPitchEditor", targets: ["StudioPitchEditor"])],
    dependencies: [.package(path: "../StudioVocalDSP")],
    targets: [
        .target(name: "StudioPitchEditor", dependencies: [
            .product(name: "StudioVocalDSP", package: "StudioVocalDSP"),
        ]),
        .testTarget(name: "StudioPitchEditorTests", dependencies: ["StudioPitchEditor"]),
    ]
)
