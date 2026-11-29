// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioDSPCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioDSPCore", targets: ["StudioDSPCore"]),
        .library(name: "CStudioDSP", targets: ["CStudioDSP"]),
    ],
    targets: [
        .target(name: "CStudioDSP"),
        .target(name: "StudioDSPCore", dependencies: ["CStudioDSP"]),
        .testTarget(name: "StudioDSPCoreTests", dependencies: ["StudioDSPCore", "CStudioDSP"]),
    ],
    cxxLanguageStandard: .cxx20
)
