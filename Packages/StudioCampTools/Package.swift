// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "StudioCampTools",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioCampTools", targets: ["StudioCampTools"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "StudioCampTools",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Resources/Teleprompter.html")]
        ),
        .testTarget(
            name: "StudioCampToolsTests",
            dependencies: ["StudioCampTools", .product(name: "GRDB", package: "GRDB.swift")]
        ),
    ]
)
