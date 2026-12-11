// swift-tools-version: 6.0
// Checks VertVid's layout math on Linux/macOS: cd Dev && swift run
import PackageDescription

let package = Package(
    name: "vertvid-dev",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "..")],
    targets: [
        .executableTarget(
            name: "vertvid-dev",
            dependencies: [.product(name: "VertVidCore", package: "vertvid")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
