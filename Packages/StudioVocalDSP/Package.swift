// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "StudioVocalDSP",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioVocalDSP", targets: ["CStudioVocalDSP"]),
        .executable(name: "studio-stretch-cli", targets: ["StudioStretchCLI"]),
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
        .executableTarget(name: "StudioStretchCLI", dependencies: ["CStudioVocalDSP"]),
        .testTarget(name: "StudioVocalDSPTests", dependencies: ["CStudioVocalDSP"]),
    ],
    cxxLanguageStandard: .cxx20
)
