import Foundation
@testable import PushGateway

/// Shared helpers for push-gateway tests: fresh temp dirs and sender doubles.
enum TestSupport {
    /// Unique temp dir per call — Swift Testing runs suites in parallel.
    static func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// Build a services container pointed at a temp dir.
    static func makeServices(
        dataDir: URL,
        mutate: (inout GatewayConfig) -> Void = { _ in },
        sender: PushSender? = nil
    ) -> GatewayServices {
        var config = GatewayConfig()
        config.dataDir = dataDir.path
        mutate(&config)
        return GatewayServices(config: config, logger: .init(label: "push-gateway-tests"), tokens: nil, sender: sender)
    }
}

/// Push sender double that records sends and can be told which tokens to
/// reject as unregistered (drives the prune path, PLAN §8).
actor CountingPushSender: PushSender {
    private var sends: [(routingID: String, token: String, kind: PushKind)] = []
    /// Tokens that fail with `.unregistered`.
    private var unregistered: Set<String> = []

    init() {}

    func failUnregistered(_ token: String) {
        unregistered.insert(token)
    }

    func send(routingID: String, token: String, kind: PushKind) async throws {
        if unregistered.contains(token) {
            throw PushDeliveryError.unregistered
        }
        sends.append((routingID, token, kind))
    }

    func recorded() -> [(routingID: String, token: String, kind: PushKind)] {
        sends
    }

    func sendCount() -> Int {
        sends.count
    }
}
