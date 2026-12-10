// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Spool",
    platforms: [
        .iOS(.v15),
        .tvOS(.v15),
        .macOS(.v12),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "Spool", targets: ["Spool"])
    ],
    targets: [
        .target(name: "Spool"),
        .testTarget(
            name: "SpoolTests",
            dependencies: ["Spool"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
