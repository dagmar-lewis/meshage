import MeshCore
import Foundation
import Logging
@testable import Relay

/// Shared helpers for relay tests: fresh temp dirs, service wiring, signed
/// envelopes, and in-memory socket doubles for hub tests.
enum TestSupport {
    /// Unique temp dir per call — Swift Testing runs suites in parallel.
    static func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// Build a full services container pointed at a temp dir.
    static func makeServices(
        dataDir: URL,
        mutate: (inout RelayConfig) -> Void = { _ in },
        push: PushNotifying? = nil
    ) -> RelayServices {
        var config = RelayConfig()
        config.dataDir = dataDir.path
        mutate(&config)
        return RelayServices(config: config, logger: Logger(label: "relay-tests"), push: push)
    }

    /// Register a software identity directly in the store.
    @discardableResult
    static func register(_ services: RelayServices, _ keystore: SoftwareIdentityKeystore) async throws -> String {
        try await services.registrations.register(keystore.publicBundle)
    }

    /// Build a signed envelope from a software identity.
    static func signedEnvelope(
        from sender: SoftwareIdentityKeystore,
        type: EnvelopeType,
        to recipient: IdentityPublicBundle? = nil,
        body: Data? = nil
    ) throws -> Envelope {
        var envelope = Envelope(type: type, to: recipient?.base64, sender: sender.publicBundle.base64, body: body)
        try envelope.sign(with: sender)
        return envelope
    }

    /// Decode a relay error frame `{"relayError":..., "ref":..., "detail":..., "retryAfterMs":...}`.
    static func relayError(from data: Data) throws -> (code: String, detail: String, ref: String?, retryAfterMs: Int?) {
        struct Frame: Codable {
            let relayError: String
            let detail: String?
            let ref: String?
            let retryAfterMs: Int?
        }
        let frame = try JSONDecoder().decode(Frame.self, from: data)
        return (frame.relayError, frame.detail ?? "", frame.ref, frame.retryAfterMs)
    }
}

/// In-memory socket double for hub tests: records everything the hub sends.
actor MockClientSocket: ClientSocket {
    nonisolated let connectionID = UUID().uuidString
    nonisolated let peer: String

    private var sent: [Data] = []
    private var closed = false

    init(peer: String = "test-peer") {
        self.peer = peer
    }

    func send(_ data: Data) {
        sent.append(data)
    }

    func close() {
        closed = true
    }

    var frames: [Data] { sent }
    var isClosed: Bool { closed }
    var frameCount: Int { sent.count }

    /// Clear the recorded frames — the test auth helpers reset after the
    /// challenge + welcome so per-test indices start at the first application
    /// frame (index 0).
    func resetFrames() {
        sent.removeAll()
    }

    /// Bounded poll until at least `count` frames arrived (hub work happens
    /// on the hub actor; this avoids continuation plumbing in tests).
    func waitForFrames(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if sent.count >= count { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return sent.count >= count
    }

    /// Bounded poll until the hub closed this socket.
    func waitForClosed(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if closed { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return closed
    }
}

/// Push-hook double that records which routing IDs were notified (and why).
actor RecordingPushNotifier: PushNotifying {
    private var notified: [(String, PushNotifyKind)] = []
    private var registrations: [(String, RelayPushToken)] = []

    func notifyOffline(routingID: String, kind: PushNotifyKind) async {
        notified.append((routingID, kind))
    }

    func registerToken(routingID: String, token: RelayPushToken) async {
        registrations.append((routingID, token))
    }

    var recorded: [(String, PushNotifyKind)] {
        notified
    }

    var routingIDs: [String] {
        notified.map(\.0)
    }

    var registeredTokens: [(String, RelayPushToken)] {
        registrations
    }
}
