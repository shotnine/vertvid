// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "ClipStack",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        // xtool bundles this library product into the iOS app.
        .library(name: "ClipStack", targets: ["ClipStack"]),
        // Platform-neutral layout math (also built and tested on Linux by Dev/).
        .library(name: "ClipStackCore", targets: ["ClipStackCore"]),
    ],
    targets: [
        .target(name: "ClipStackCore"),
        .target(name: "ClipStack", dependencies: ["ClipStackCore"]),
    ],
    swiftLanguageModes: [.v5]
)
