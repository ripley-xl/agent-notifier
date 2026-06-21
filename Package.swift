// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentNotifier",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "agent-notifier", targets: ["AgentNotifier"]),
        .executable(name: "agent-notifier-bridge", targets: ["codeisland-bridge"]),
        .executable(name: "codeisland-bridge", targets: ["codeisland-bridge"]),
    ],
    dependencies: [
        // Sparkle — auto-update framework. Pinned to 2.6+ for stable
        // SPUStandardUpdaterController + ed25519 signature verification.
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.6.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
    ],
    targets: [
        .target(
            name: "AgentNotifierCore",
            path: "Sources/CodeIslandCore"
        ),
        .executableTarget(
            name: "AgentNotifier",
            dependencies: [
                "AgentNotifierCore",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/CodeIsland",
            resources: [
                .copy("Resources")
            ]
        ),
        .executableTarget(
            name: "codeisland-bridge",
            dependencies: ["AgentNotifierCore"],
            path: "Sources/CodeIslandBridge"
        ),
        .testTarget(
            name: "AgentNotifierCoreTests",
            dependencies: ["AgentNotifierCore"],
            path: "Tests/CodeIslandCoreTests"
        ),
        .testTarget(
            name: "AgentNotifierTests",
            dependencies: [
                "AgentNotifier",
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Tests/CodeIslandTests"
        ),
    ]
)
