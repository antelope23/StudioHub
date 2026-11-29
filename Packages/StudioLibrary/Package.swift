// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioLibrary",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioLibrary", targets: ["StudioLibrary"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "StudioLibrary",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Resources/beat_analysis.py")]),
        .testTarget(
            name: "StudioLibraryTests",
            dependencies: ["StudioLibrary", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Fixtures/structure_adapter_check.py")]),
    ]
)
