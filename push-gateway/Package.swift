// swift-tools-version:6.0
import PackageDescription

// Push gateway (PLAN §8): content-free APNs pings so killed apps wake and
// pull from their relay. Vapor is not yet strict-concurrency-ready, so the
// PushGateway target compiles in Swift 5 language mode.
let package = Package(
    name: "push-gateway",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        // HTTP server.
        .package(url: "https://github.com/vapor/vapor.git", from: "4.100.0"),
        // APNs HTTP/2 client with JWT (.p8) auth. Note: the product is named
        // "APNS" (target), exported alongside the types-only "APNSCore".
        .package(url: "https://github.com/swift-server-community/APNSwift.git", from: "5.0.0"),
        // Shared protocol types — routing-ID formatting/validation (PLAN §5).
        .package(path: "../MeshCore"),
        // P-256 key parsing for the APNs .p8 auth key.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.5.0"..<"4.0.0"),
        // NIOCore types used by the APNs client (event-loop group provider).
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    ],
    targets: [
        .executableTarget(
            name: "PushGateway",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "APNS", package: "APNSwift"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "MeshCore", package: "MeshCore"),
                .product(name: "NIOCore", package: "swift-nio"),
            ],
            path: "Sources/push-gateway"
        ),
        .testTarget(
            name: "PushGatewayTests",
            dependencies: [
                .target(name: "PushGateway"),
                .product(name: "XCTVapor", package: "vapor"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
