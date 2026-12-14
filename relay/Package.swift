// swift-tools-version:6.0
import PackageDescription

// The relay is the ONE Docker image (PLAN §7). Vapor is not yet
// strict-concurrency-ready, so the Relay target compiles in Swift 5 language
// mode while still using the Swift 6 toolchain.
let package = Package(
    name: "relay",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        // HTTP + WebSocket server.
        .package(url: "https://github.com/vapor/vapor.git", from: "4.100.0"),
        // HTTP client used by the fire-and-forget push hook (PLAN §8).
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        // The shared protocol library — the relay speaks ChatCore envelopes (PLAN §5).
        .package(path: "../ChatCore"),
        // ByteBuffer for the push-hook request bodies (shared with async-http-client).
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    ],
    targets: [
        .executableTarget(
            name: "Relay",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "ChatCore", package: "ChatCore"),
            ],
            path: "Sources/relay"
        ),
        .testTarget(
            name: "RelayTests",
            dependencies: [
                .target(name: "Relay"),
                .product(name: "XCTVapor", package: "vapor"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
