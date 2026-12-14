// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MeshCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "MeshCore", targets: ["MeshCore"]),
    ],
    dependencies: [
        // Pure-Swift crypto (P-256, HPKE, AES-GCM, HKDF, SHA-2) — works on
        // Apple platforms AND Linux, so the relay and push gateway share it.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.5.0"..<"4.0.0"),
    ],
    targets: [
        .target(name: "MeshCore", dependencies: [.product(name: "Crypto", package: "swift-crypto")]),
        .testTarget(name: "MeshCoreTests", dependencies: ["MeshCore"]),
    ]
)
