// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VibeUsage",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        .executableTarget(
            name: "VibeUsage",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "VibeUsage",
            exclude: ["Info.plist"],
            resources: [
                .process("Resources"),
                .copy("../docs/SKIN_DATA_INTERFACE.zh-CN.md"),
                // Copied as a tree: every skin keeps its own folder, so their
                // `manifest.json` files never collide (`.process` flattens).
                .copy("BuiltInSkins")
            ]
        ),
        .testTarget(
            name: "VibeUsageTests",
            dependencies: ["VibeUsage"]
        )
    ]
)
