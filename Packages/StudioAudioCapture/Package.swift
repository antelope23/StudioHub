// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioAudioCapture",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioAudioCapture", targets: ["StudioAudioCapture"]),
    ],
    dependencies: [
        .package(path: "../StudioDSPCore"),
    ],
    targets: [
        .target(
            name: "CStudioCapture",
            dependencies: [.product(name: "CStudioDSP", package: "StudioDSPCore")],
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        .target(
            name: "StudioAudioCapture",
            dependencies: ["CStudioCapture", .product(name: "CStudioDSP", package: "StudioDSPCore")],
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("DiskArbitration")]
        ),
        .testTarget(name: "StudioAudioCaptureTests", dependencies: ["StudioAudioCapture"]),
    ],
    cxxLanguageStandard: .cxx20
)
