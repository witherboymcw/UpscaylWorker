// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UpscaylEngine",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(name: "UpscaylEngine", targets: ["UpscaylEngine"])
    ],
    targets: [
        .binaryTarget(
            name: "UpscaylNative",
            path: "Frameworks/UpscaylNative.xcframework"
        ),
        .target(
            name: "UpscaylEngine",
            dependencies: ["UpscaylNative"],
            path: "Sources/UpscaylEngine",
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Foundation"),
                .linkedFramework("IOSurface"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
                .linkedFramework("IOKit", .when(platforms: [.macOS])),
                .linkedLibrary("c++"),
                .linkedLibrary("z")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
