// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "VertVid",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        // xtool bundles this library product into the iOS app.
        .library(name: "VertVid", targets: ["VertVid"]),
        // Platform-neutral layout math (also built and tested on Linux by Dev/).
        .library(name: "VertVidCore", targets: ["VertVidCore"]),
    ],
    targets: [
        .target(name: "VertVidCore"),
        .target(name: "VertVid", dependencies: ["VertVidCore"]),
    ],
    swiftLanguageModes: [.v5]
)
