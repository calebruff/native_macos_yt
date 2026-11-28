// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Vela",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(name: "VelaCore", targets: ["VelaCore"]),
        .library(name: "VelaPlayback", targets: ["VelaPlayback"]),
        .library(name: "VelaState", targets: ["VelaState"]),
        .executable(name: "Vela", targets: ["Vela"])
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
        .target(
            name: "VelaState",
            dependencies: ["VelaCore", "VelaPlayback"],
            path: "Sources/VelaState"
        ),
        .executableTarget(
            name: "Vela",
            dependencies: ["VelaCore", "VelaPlayback", "VelaState"],
            path: "Sources/Vela"
        ),
        .testTarget(
            name: "VelaCoreTests",
            dependencies: ["VelaCore"],
            path: "Tests/VelaCoreTests"
        ),
        .testTarget(
            name: "VelaIntegrationTests",
            dependencies: ["VelaCore", "VelaPlayback", "VelaState"],
            path: "Tests/VelaIntegrationTests"
        )
    ]
)
