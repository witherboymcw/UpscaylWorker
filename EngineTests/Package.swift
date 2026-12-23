// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UpscaylEngineTests",
    platforms: [.iOS(.v16), .macOS(.v13)],
    dependencies: [
        .package(path: "../Engine")
    ],
    targets: [
        .testTarget(
            name: "UpscaylEngineTests",
            dependencies: [.product(name: "UpscaylEngine", package: "Engine")]
        )
    ],
    swiftLanguageModes: [.v6]
)
