// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PaperStrip",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "PaperStripCore", targets: ["PaperStripCore"]),
        .executable(name: "paperstrip", targets: ["PaperStrip"]),
        .executable(name: "paperstripctl", targets: ["PaperStripCLI"]),
    ],
    targets: [
        .target(
            name: "PaperStripCore",
            path: "Sources/PaperStripCore"
        ),
        .executableTarget(
            name: "PaperStrip",
            dependencies: ["PaperStripCore"],
            path: "Sources/PaperStrip"
        ),
        .executableTarget(
            name: "PaperStripCLI",
            dependencies: ["PaperStripCore"],
            path: "Sources/PaperStripCLI"
        ),
        .testTarget(
            name: "PaperStripCoreTests",
            dependencies: ["PaperStripCore"],
            path: "Tests/PaperStripCoreTests"
        ),
    ]
)
