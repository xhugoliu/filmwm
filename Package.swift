// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FilmWM",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "FilmWMCore", targets: ["FilmWMCore"]),
        .executable(name: "filmwm", targets: ["FilmWM"]),
        .executable(name: "filmwmctl", targets: ["FilmWMCLI"]),
    ],
    targets: [
        .target(
            name: "FilmWMCore",
            path: "Sources/FilmWMCore"
        ),
        .executableTarget(
            name: "FilmWM",
            dependencies: ["FilmWMCore"],
            path: "Sources/FilmWM"
        ),
        .executableTarget(
            name: "FilmWMCLI",
            dependencies: ["FilmWMCore"],
            path: "Sources/FilmWMCLI"
        ),
        .testTarget(
            name: "FilmWMCoreTests",
            dependencies: ["FilmWMCore"],
            path: "Tests/FilmWMCoreTests"
        ),
    ]
)
