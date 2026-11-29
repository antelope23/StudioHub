// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioAudioCapture",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioAudioCapture", targets: ["StudioAudioCapture"]),
    ],
    targets: [
        .target(name: "StudioAudioCapture"),
        .testTarget(name: "StudioAudioCaptureTests", dependencies: ["StudioAudioCapture"]),
    ]
)
