import Crypto
import Foundation
import Logging
import MeshCore
import RelayCore
@testable import Relay

/// Shared helpers for the Vapor-layer tests: fresh temp dirs, service
/// wiring, and signed envelopes.
enum TestSupport {
    /// Unique temp dir per call — test cases run in parallel.
    static func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// Build a full services container pointed at a temp dir.
    static func makeServices(
        dataDir: URL,
        mutate: (inout RelayConfig) -> Void = { _ in },
        push: PushNotifying? = nil
    ) throws -> RelayServices {
        var config = RelayConfig()
        config.dataDir = dataDir.path
        mutate(&config)
        return try RelayServices(config: config, logger: Logger(label: "relay-tests"), push: push)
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
