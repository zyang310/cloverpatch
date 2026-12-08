// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CloverPatch",
    platforms: [.macOS(.v14)],
    targets: [
        // The wallpaper app itself.
        .executableTarget(
            name: "CloverPatch",
            path: "Sources/CloverPatch",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))]
        ),
        // Build-time tool: runs the design's own drawing code in WebKit and saves the
        // clover, flower and ground artwork for each style into Resources/styles.
        .executableTarget(
            name: "Bake",
            path: "Sources/Bake"
        ),
    ]
)
