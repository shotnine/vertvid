// swift-tools-version: 6.0
// Checks ClipStack's layout math on Linux/macOS: cd Dev && swift run
import PackageDescription

let package = Package(
    name: "clipstack-dev",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "..")],
    targets: [
        .executableTarget(
            name: "clipstack-dev",
            dependencies: [.product(name: "ClipStackCore", package: "clipstack")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
