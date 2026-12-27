// swift-tools-version:6.0
import PackageDescription

// The relay is the ONE Docker image (PLAN §7): this package is the Vapor
// server layer — HTTP routes, streamed blobs, the push HTTP hook and the TTL
// sweep. Everything protocol-related (the WebSocket hub, stores, limits, the
// relay identity, metrics) lives in RelayCore, which has no Vapor dependency
// so the iOS app's tests can run the same hub in-process.
//
// Vapor is not yet strict-concurrency-ready, so this target compiles in Swift
// 5 language mode while still using the Swift 6 toolchain.
let package = Package(
    name: "relay",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        // HTTP + WebSocket server.
        .package(url: "https://github.com/vapor/vapor.git", from: "4.100.0"),
        // WebSocket client for the load generator (PLAN-v5 §5.7); Vapor pins
        // the same version, so the resolved pin stays untouched.
        .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.15.0"),
        // HTTP client used by the fire-and-forget push hook (PLAN §8) and by
        // the load generator's admin/blob scenarios.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        // The shared protocol library — the relay speaks MeshCore envelopes (PLAN §5).
        .package(path: "../MeshCore"),
        // The transport-free relay core: hub, stores, limits, metrics.
        .package(path: "../RelayCore"),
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
                .product(name: "MeshCore", package: "MeshCore"),
                .product(name: "RelayCore", package: "RelayCore"),
            ],
            path: "Sources/relay"
        ),
        // The protocol-accurate load generator (PLAN-v5 §5.7): virtual clients
        // with real MeshCore identities speaking the real hub protocol over
        // WebSocketKit. It must NOT be part of the shipped image (the
        // Dockerfile builds `--product Relay` only).
        .executableTarget(
            name: "loadgen",
            dependencies: [
                .product(name: "WebSocketKit", package: "websocket-kit"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                // MultiThreadedEventLoopGroup for the client's event loops.
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "MeshCore", package: "MeshCore"),
            ],
            path: "Sources/loadgen"
        ),
        .testTarget(
            name: "RelayTests",
            dependencies: [
                .target(name: "Relay"),
                .product(name: "XCTVapor", package: "vapor"),
                .product(name: "RelayCore", package: "RelayCore"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
