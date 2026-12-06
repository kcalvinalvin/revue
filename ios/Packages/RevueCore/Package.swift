// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "RevueCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "RevueCore", targets: ["RevueCore"]),
    ],
    targets: [
        .target(
            name: "RevueCore",
            path: "Sources/RevueCore"
        ),
        .testTarget(
            name: "RevueCoreTests",
            dependencies: ["RevueCore"],
            path: "Tests/RevueCoreTests"
        ),
    ]
)
