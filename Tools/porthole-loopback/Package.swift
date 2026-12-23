// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "porthole-loopback",
    platforms: [
        .macOS(.v26)
    ],
    dependencies: [
        .package(path: "../../Packages/PortholeKit")
    ],
    targets: [
        .executableTarget(
            name: "porthole-loopback",
            dependencies: [
                .product(name: "PortholeKit", package: "PortholeKit")
            ],
            path: "Sources/PortholeLoopback"
        )
    ],
    swiftLanguageModes: [.v6]
)
