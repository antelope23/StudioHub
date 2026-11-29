// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioLibrary",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioLibrary", targets: ["StudioLibrary"]),
    ],
    targets: [
        .target(name: "StudioLibrary"),
        .testTarget(name: "StudioLibraryTests", dependencies: ["StudioLibrary"]),
    ]
)
