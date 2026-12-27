import Foundation
@testable import PushGateway

/// Shared helpers for push-gateway tests: fresh temp dirs and sender doubles.
enum TestSupport {
    /// Unique temp dir per call — Swift Testing runs suites in parallel.
    static func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// Build a services container pointed at a temp dir. The stale-token
    /// pruner is off — tests drive sweeps explicitly.
    static func makeServices(
        dataDir: URL,
        mutate: (inout GatewayConfig) -> Void = { _ in },
        sender: PushSender? = nil
    ) -> GatewayServices {
        var config = GatewayConfig()
        config.dataDir = dataDir.path
        config.pruneIntervalSeconds = 0
        mutate(&config)
        return GatewayServices(config: config, logger: .init(label: "push-gateway-tests"), tokens: nil, sender: sender)
    }
}

/// Push sender double that records sends and can be told which tokens to
/// reject as unregistered (drives the prune path, PLAN §8).
actor CountingPushSender: PushSender {
    /// One recorded send (preview/conv exactly as the routes passed them).
    struct Send: Sendable, Equatable {
        let routingID: String
        let token: String
        let kind: PushKind
        let preview: String?
        let conv: String?
    }

    private var sends: [Send] = []
    /// Tokens that fail with `.unregistered`.
    private var unregistered: Set<String> = []
    /// Tokens that fail with `.rejected` (APNs refused for another reason).
    private var rejected: Set<String> = []

    init() {}

    func failUnregistered(_ token: String) {
        unregistered.insert(token)
    }

    func failRejected(_ token: String) {
        rejected.insert(token)
    }

    func send(routingID: String, token: String, kind: PushKind, preview: String?, conv: String?) async throws {
        if unregistered.contains(token) {
            throw PushDeliveryError.unregistered
        }
        if rejected.contains(token) {
            throw PushDeliveryError.rejected("BadTopic (status 400)")
        }
        sends.append(Send(routingID: routingID, token: token, kind: kind, preview: preview, conv: conv))
    }

    func recorded() -> [Send] {
        sends
    }

    func sendCount() -> Int {
        sends.count
    }
}
