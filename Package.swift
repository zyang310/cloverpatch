// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CloverPatch",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Auto-update: checks cloverpatch.garden/appcast.xml for signed, notarized releases.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        // The wallpaper app itself.
        .executableTarget(
            name: "CloverPatch",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/CloverPatch",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))],
            // the app bundle carries Sparkle.framework in Contents/Frameworks
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        // Build-time tool: runs the design's own drawing code in WebKit and saves the
        // clover, flower and ground artwork for each style into Resources/styles.
        .executableTarget(
            name: "Bake",
            path: "Sources/Bake"
        ),
    ]
)
