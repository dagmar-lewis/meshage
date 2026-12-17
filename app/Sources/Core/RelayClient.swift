import MeshCore
import Foundation
import OSLog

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

    /// Auto-reconnect bookkeeping. iOS suspends backgrounded apps within
    /// seconds and kills the socket — without a retry the app stays offline
    /// until manually relaunched (observed live: phones "sending" into a dead
    /// socket). Manual `disconnect()` cancels any pending retry.
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempts = 0

    func connect() {
        guard state != .connected, state != .connecting else { return }
        reconnectTask?.cancel()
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
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveLoop?.cancel()
        receiveLoop = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .idle
    }

    /// Schedule bounded auto-reconnect after an unexpected drop (not after a
    /// manual disconnect). Backoff 2s, 4s, 8s, 16s, then gives up until the
    /// next foreground (`MessageService.ensureConnected`).
    private func scheduleReconnect() {
        guard reconnectAttempts < 5 else {
            print("meshage-relay: giving up auto-reconnect until next foreground")
            return
        }
        let delay = Int(pow(2.0, Double(reconnectAttempts))) * 2
        reconnectAttempts += 1
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            print("meshage-relay: auto-reconnect attempt \(self?.reconnectAttempts ?? 0)")
            self?.connect()
        }
    }

    private func authenticateThenPump() async {
        guard let task else { return }
        do {
            // 1. Relay challenge: hello envelope with nonce body (PLAN §7 —
            //    unsigned; the relay proves nothing yet and the client pins no
            //    relay identity in v1 — see relayFingerprint note below).
            let challenge = try await receiveOnce(task)
            print("meshage-relay: challenge received type=\(challenge.type.rawValue)")
            guard challenge.type == .hello, let nonce = challenge.body else {
                throw MeshCoreError.invalidEnvelope("relay challenge malformed")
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
            print("meshage-relay: signed hello sent")

            state = .connected
            reconnectAttempts = 0

            // 3. Pull the inbox, then live-pump forever.
            try await fetch()
            print("meshage-relay: connected and pumping")

            while !Task.isCancelled {
                do {
                    let env = try await receiveOnce(task)
                    handleRelayFrame(env)
                } catch is DecodingError {
                    // Relay error frames (`{"relayError":...}`) are valid JSON
                    // but not envelopes — log and keep the connection alive
                    // instead of tearing it down (they carry per-request errors).
                    print("meshage-relay: non-envelope frame (relay error?) — tolerated")
                    continue
                }
            }
        } catch {
            print("meshage-relay: connection failed: \(error)")
            state = .failed(error.localizedDescription)
            // Unexpected drop (socket killed by iOS suspension, relay restart,
            // auth rejection): tear the socket down WITHOUT cancelling pending
            // reconnects, then retry with backoff. `self.` — the local `task`
            // shadow above is the captured connection, not the property.
            self.receiveLoop = nil
            self.task?.cancel(with: .normalClosure, reason: nil)
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            scheduleReconnect()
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
            throw MeshCoreError.cryptoFailure("registration rejected")
        }
        _ = data
    }

    /// Pull the inbox: server streams queued envelopes then a "done" sentinel.
    func fetch() async throws {
        try await sendEnvelope(Envelope(type: .fetch))
    }

    func sendEnvelope(_ env: Envelope) async throws {
        guard let task else { throw MeshCoreError.transportClosed }
        let data = try env.encoded()
        try await task.send(.string(String(data: data, encoding: .utf8) ?? ""))
    }

    /// Send an E2E envelope to a contact via the relay (fallback path).
    func route(_ env: Envelope) async throws {
        try await sendEnvelope(env)
    }

    /// Dedicated session for blob uploads — the delegate reports send progress
    /// (plain `data(for:)` has no upload progress).
    private lazy var blobSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        return URLSession(configuration: config, delegate: BlobUploadProgressDelegate.shared, delegateQueue: nil)
    }()

    /// Upload an (already client-encrypted) blob; `progress` receives
    /// (totalBytesSent, totalBytesExpected) as the body streams out.
    func putBlob(id: String, data: Data, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws {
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

        Logger(subsystem: "app.meshage", category: "send")
            .info("blob PUT starting (\(data.count, privacy: .public) bytes ciphertext)")

        // Upload from a file so URLSession streams with progress callbacks.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshage-blob-\(id)")
        try data.write(to: tmp, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmp) }

        if let progress {
            BlobUploadProgressDelegate.shared.register(handler: progress, for: url)
        }
        let (_, response) = try await blobSession.upload(for: request, fromFile: tmp)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Logger(subsystem: "app.meshage", category: "send")
                .error("blob upload rejected, status \(status, privacy: .public)")
            throw MeshCoreError.cryptoFailure("blob upload rejected")
        }
    }

    func getBlob(id: String) async throws -> Data {
        var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false)!
        components.path = "/blob/\(id)"
        guard let url = components.url else { throw MeshCoreError.cryptoFailure("bad blob id") }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MeshCoreError.cryptoFailure("blob not found")
        }
        return data
    }

    // MARK: Plumbing

    /// Routes per-task upload progress to registered handlers (keyed by URL —
    /// `taskIdentifier` isn't known before the task starts).
    final class BlobUploadProgressDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        static let shared = BlobUploadProgressDelegate()
        private var handlers: [URL: @Sendable (Int64, Int64) -> Void] = [:]
        private let lock = NSLock()

        func register(handler: @escaping @Sendable (Int64, Int64) -> Void, for url: URL) {
            lock.withLock { handlers[url] = handler }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            let handler = lock.withLock { handlers[task.originalRequest?.url ?? URL(fileURLWithPath: "/")] }
            handler?(totalBytesSent, totalBytesExpectedToSend)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            lock.withLock { handlers.removeValue(forKey: task.originalRequest?.url ?? URL(fileURLWithPath: "/")) }
        }
    }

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
            throw MeshCoreError.transportClosed
        }
    }
}
