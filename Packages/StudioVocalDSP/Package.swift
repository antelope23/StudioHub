// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "StudioVocalDSP",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioVocalDSP", targets: ["CStudioVocalDSP"]),
        .executable(name: "studio-stretch-cli", targets: ["StudioStretchCLI"]),
        .executable(name: "studio-preset-render-cli", targets: ["StudioPresetRenderCLI"]),
    ],
    targets: [
        .target(
            name: "CStudioVocalDSP",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("Vendor/NAMCore/Dependencies/eigen"),
                .headerSearchPath("Vendor/NAMCore/Dependencies/nlohmann"),
                .headerSearchPath("Vendor/SignalsmithLinear/include"),
                .define("NAM_SAMPLE_FLOAT"),
                .define("NAM_ENABLE_A2_FAST"),
                .define("EIGEN_MPL2_ONLY"),
                .define("EIGEN_DONT_PARALLELIZE"),
                .define("SIGNALSMITH_USE_ACCELERATE"),
            ],
            linkerSettings: [.linkedFramework("Accelerate")]
        ),
        .target(name: "StudioAudioCLI"),
        .executableTarget(name: "StudioStretchCLI", dependencies: ["CStudioVocalDSP", "StudioAudioCLI"]),
        .executableTarget(name: "StudioPresetRenderCLI", dependencies: ["CStudioVocalDSP", "StudioAudioCLI"]),
        .testTarget(name: "StudioVocalDSPTests", dependencies: ["CStudioVocalDSP", "StudioAudioCLI"]),
    ],
    cxxLanguageStandard: .cxx20
)
