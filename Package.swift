// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "player",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "player", targets: ["player"]),
    ],
    targets: [
        .target(
            name: "PlayerCore",
            resources: [
                .copy("Resources/index.html"),
            ]
        ),
        .executableTarget(
            name: "player",
            dependencies: ["PlayerCore"]
        ),
        .testTarget(
            name: "PlayerTests",
            dependencies: ["PlayerCore"]
        ),
    ]
)
