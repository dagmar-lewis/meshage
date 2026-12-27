// swift-tools-version:6.0
import PackageDescription

// The transport-free heart of the relay: the WebSocket hub, its stores
// (SQLite), limits, blocklist, relay identity and metrics. It has no Vapor
// dependency, so the Vapor server and the iOS app's end-to-end tests can both
// drive the exact same hub code in-process.
//
// Compiled in Swift 5 language mode to match the relay server package.
let package = Package(
    name: "RelayCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "RelayCore", targets: ["RelayCore"]),
    ],
    dependencies: [
        // Envelopes, relay frames, the relay handshake and proof of work.
        .package(path: "../MeshCore"),
        // Structured logging.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.17.2"),
    ],
    targets: [
        .target(
            name: "RelayCore",
            dependencies: [
                "MeshCore",
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/RelayCore"
        ),
        .testTarget(
            name: "RelayCoreTests",
            dependencies: ["RelayCore"],
            path: "Tests/RelayCoreTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
