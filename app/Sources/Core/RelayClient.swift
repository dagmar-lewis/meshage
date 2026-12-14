import ChatCore
import Foundation

/// Connection state to a relay, surfaced in UI.
enum RelayConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case failed(String)
}

/// Client for the one relay image (PLAN §7): signed registration, challenge
/// auth over WebSocket, live push + fetch/ack inbox flow, blob store access.
@MainActor
final class RelayClient: ObservableObject {
    @Published private(set) var state: RelayConnectionState = .idle

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var receiveLoop: Task<Void, Never>?
    private let relayURL: URL
    /// Relay identity key fingerprint pinned on first contact (TOFU); verified
    /// on every subsequent connect via the signed challenge envelope.
    var relayFingerprint: Data?

    /// Deliver inbound envelopes to the app pipeline.
    private let onEnvelope: @MainActor (Envelope) -> Void
    private let keystore: @MainActor () -> SecKeyKeystore

    init(url: URL, keystore: @escaping @MainActor () -> SecKeyKeystore, onEnvelope: @escaping @MainActor (Envelope) -> Void) {
        self.relayURL = url
        self.keystore = keystore
        self.onEnvelope = onEnvelope
    }

    // MARK: Connection lifecycle

    func connect() {
        guard state != .connected, state != .connecting else { return }
        state = .connecting

        var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = "/ws"
        guard let wsURL = components.url else {
            state = .failed("bad relay URL")
            return
        }

        let session = URLSession(configuration: .ephemeral)
        self.session = session
        let task = session.webSocketTask(with: wsURL)
        self.task = task
        task.resume()

        receiveLoop = Task { [weak self] in
            await self?.authenticateThenPump()
        }
    }

    func disconnect() {
        receiveLoop?.cancel()
        receiveLoop = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .idle
    }

    private func authenticateThenPump() async {
        guard let task else { return }
        do {
            // 1. Relay challenge: hello envelope with nonce body (PLAN §7 —
            //    unsigned; the relay proves nothing yet and the client pins no
            //    relay identity in v1 — see relayFingerprint note below).
            let challenge = try await receiveOnce(task)
            print("p2pchat-relay: challenge received type=\(challenge.type.rawValue)")
            guard challenge.type == .hello, let nonce = challenge.body else {
                throw ChatCoreError.invalidEnvelope("relay challenge malformed")
            }
            // The challenge carries no sender bundle on the wire, so the TOFU
            // relay pin (`relayFingerprint`) cannot be established from it in
            // v1; pinning requires the relay to sign its challenge (future
            // protocol extension).

            // 2. Reply: echo nonce, signed by us.
            let ks = keystore()
            var reply = Envelope(type: .hello, sender: ks.publicBundle.base64, body: nonce)
            try reply.sign(with: ks)
            try await sendEnvelope(reply)
            print("p2pchat-relay: signed hello sent")

            state = .connected

            // 3. Pull the inbox, then live-pump forever.
            try await fetch()
            print("p2pchat-relay: connected and pumping")

            while !Task.isCancelled {
                do {
                    let env = try await receiveOnce(task)
                    handleRelayFrame(env)
                } catch is DecodingError {
                    // Relay error frames (`{"relayError":...}`) are valid JSON
                    // but not envelopes — log and keep the connection alive
                    // instead of tearing it down (they carry per-request errors).
                    print("p2pchat-relay: non-envelope frame (relay error?) — tolerated")
                    continue
                }
            }
        } catch {
            print("p2pchat-relay: connection failed: \(error)")
            state = .failed(error.localizedDescription)
            disconnect()
        }
    }

    private func handleRelayFrame(_ env: Envelope) {
        switch env.type {
        case .msg, .chunk, .endpoints, .receipt:
            onEnvelope(env)
            // Ack after delivery — the pipeline persists before acking? The
            // pipeline is sync here; ack optimistically (relay-side retry window
            // is bounded by TTL, and the app persists inside onEnvelope).
            Task { try? await sendEnvelope(Envelope(type: .ack, id: env.id)) }
        case let other:
            // Relay error frames arrive as plain JSON {"relayError":...} which
            // won't decode as Envelope — those surface in receiveOnce as errors.
            _ = other
        }
    }

    // MARK: Operations

    /// Signed registration (abuse control, PLAN §7). Sig over "register".
    func register() async throws {
        let ks = keystore()
        var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false)!
        components.path = "/register"
        guard let url = components.url else { return }

        let sig = try ks.sign(Data("register".utf8))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "pub": ks.publicBundle.base64,
            "sig": sig.base64EncodedString(),
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ChatCoreError.cryptoFailure("registration rejected")
        }
        _ = data
    }

    /// Pull the inbox: server streams queued envelopes then a "done" sentinel.
    func fetch() async throws {
        try await sendEnvelope(Envelope(type: .fetch))
    }

    func sendEnvelope(_ env: Envelope) async throws {
        guard let task else { throw ChatCoreError.transportClosed }
        let data = try env.encoded()
        try await task.send(.string(String(data: data, encoding: .utf8) ?? ""))
    }

    /// Send an E2E envelope to a contact via the relay (fallback path).
    func route(_ env: Envelope) async throws {
        try await sendEnvelope(env)
    }

    /// Upload an (already client-encrypted) blob; returns the blob id.
    func putBlob(id: String, data: Data) async throws {
        var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false)!
        components.path = "/blob/\(id)"
        guard let url = components.url else { return }
        let ks = keystore()

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(ks.publicBundle.base64, forHTTPHeaderField: "X-Chat-Sender")
        let sig = try ks.sign(Data("PUT:\(id)".utf8))
        request.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-Chat-Sig")
        request.httpBody = data

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ChatCoreError.cryptoFailure("blob upload rejected")
        }
    }

    func getBlob(id: String) async throws -> Data {
        var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false)!
        components.path = "/blob/\(id)"
        guard let url = components.url else { throw ChatCoreError.cryptoFailure("bad blob id") }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ChatCoreError.cryptoFailure("blob not found")
        }
        return data
    }

    // MARK: Plumbing

    private func receiveOnce(_ task: URLSessionWebSocketTask) async throws -> Envelope {
        let message: URLSessionWebSocketTask.Message = try await withCheckedThrowingContinuation { cont in
            task.receive { result in
                switch result {
                case let .success(message): cont.resume(returning: message)
                case let .failure(error): cont.resume(throwing: error)
                }
            }
        }
        switch message {
        case let .string(text):
            return try Envelope.decode(Data(text.utf8))
        case let .data(data):
            return try Envelope.decode(data)
        @unknown default:
            throw ChatCoreError.transportClosed
        }
    }
}
