// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MindPalaceApp",
    platforms: [.macOS(.v13)],
    dependencies: [],       // No external dependencies — avoids unsafe-flag issues
    targets: [
        .executableTarget(
            name: "MindPalaceApp",
            dependencies: [],
            path: "Sources/MindPalaceApp",
            resources: [
                .copy("Resources/index.html"),
                .copy("Resources/sw.js"),
                .copy("Resources/manifest.json"),
                .copy("Resources/icon.png"),
                .copy("Resources/home.png"),
                .copy("Resources/home_portrait.png"),
                .copy("Resources/apple-touch-icon.png"),
            ]
        ),
    ]
)
