// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Vela",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(
            name: "VelaCore",
            targets: ["VelaCore"]
        ),
        .library(
            name: "VelaPlayback",
            targets: ["VelaPlayback"]
        ),
        .executable(
            name: "Vela",
            targets: ["Vela"]
        )
    ],
    targets: [
        .target(
            name: "VelaCore",
            path: "Sources/VelaCore"
        ),
        .target(
            name: "VelaPlayback",
            dependencies: ["VelaCore"],
            path: "Sources/VelaPlayback"
        ),
        .executableTarget(
            name: "Vela",
            dependencies: ["VelaCore", "VelaPlayback"],
            path: "Sources/Vela"
        ),
        .testTarget(
            name: "VelaCoreTests",
            dependencies: ["VelaCore"],
            path: "Tests/VelaCoreTests"
        )
    ]
)
