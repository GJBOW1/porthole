// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PortholeKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
    ],
    products: [
        .library(name: "PortholeCrypto", targets: ["PortholeCrypto"]),
        .library(name: "PortholeProtocol", targets: ["PortholeProtocol"]),
        .library(name: "PortholeTransport", targets: ["PortholeTransport"]),
        .library(name: "PortholeKit", targets: ["PortholeCrypto", "PortholeProtocol", "PortholeTransport"])
    ],
    targets: [
        .target(
            name: "PortholeCrypto",
            path: "Sources/PortholeCrypto"
        ),
        .target(
            name: "PortholeProtocol",
            dependencies: ["PortholeCrypto"],
            path: "Sources/PortholeProtocol"
        ),
        .target(
            name: "PortholeTransport",
            dependencies: ["PortholeCrypto", "PortholeProtocol"],
            path: "Sources/PortholeTransport"
        ),
        .testTarget(
            name: "PortholeCryptoTests",
            dependencies: ["PortholeCrypto"],
            path: "Tests/PortholeCryptoTests"
        ),
        .testTarget(
            name: "PortholeProtocolTests",
            dependencies: ["PortholeProtocol"],
            path: "Tests/PortholeProtocolTests"
        ),
        .testTarget(
            name: "PortholeTransportTests",
            dependencies: ["PortholeCrypto", "PortholeProtocol", "PortholeTransport"],
            path: "Tests/PortholeTransportTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
