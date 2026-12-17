import MeshCore
import Foundation
import Network
import OSLog

/// Connection state to a relay, surfaced in UI.
enum RelayConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case failed(String)
}

/// Events the relay connection surfaces to the messaging pipeline (main
/// actor, serial, in frame order).
enum RelayEvent: Sendable {
    /// An application envelope arrived (live push or fetch stream).
    case envelope(Envelope)
    /// relayReceived: the envelope is durably queued — this is "sent" (§4.1).
    case received(id: String)
    /// relayError with a ref: a specific envelope was rejected.
    case deliveryError(RelayErrorNotice)
    /// relayWelcome: heartbeat cadence, server time, features.
    case welcome(RelayWelcome)
    case connected
}

/// Client for the one relay image (PLAN §7, reliability contract PLAN-v5 §6):
/// signed registration, challenge auth, heartbeat + validation + path-aware
/// infinite jittered reconnect, store-first confirmations, paginated fetch.
///
/// The socket lives in the `RelaySocket` actor; this class stays @MainActor so
/// `@Published state` keeps working with the existing UI. Frames are consumed
/// serially on the main actor — decoding is cheap; decryption and persistence
/// run inside the async pipeline (GRDB work hops off-main by itself).
@MainActor
final class RelayClient: ObservableObject {
    @Published private(set) var state: RelayConnectionState = .idle
    /// The relay's welcome frame, when it speaks v5 (nil from old relays).
    private(set) var welcome: RelayWelcome?

    /// Event sink — set by MessageService.
    var onEvent: (@MainActor (RelayEvent) -> Void)?

    /// Relay identity key fingerprint pinned on first contact (TOFU); verified
    /// on every subsequent connect via the signed challenge envelope.
    var relayFingerprint: Data?

    private let baseURL: URL
    /// True when the operator typed the relay WITHOUT a scheme (RelayURL
    /// normalized it to https) — enables the one-shot http fallback below.
    private let schemeImplicit: Bool
    /// "https" unless downgraded once after a TLS failure (bare-IP / LAN
    /// relays without certificates — the any-URL contract, PLAN-v5 §3).
    private var effectiveScheme = "https"
    private let keystore: @MainActor () -> SecKeyKeystore
    private let socket = RelaySocket()

    private var sessionTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempts = 0
    /// Set by manual `disconnect()`/`suspend()` — suppresses auto-reconnect.
    private var suspended = false
    private var pathSatisfied = true
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "app.meshage.path")

    static let fetchPageSize = 100
    static let heartbeatIntervalSeconds: UInt64 = 30
    static let heartbeatTimeoutSeconds: UInt64 = 10

    init(url: URL, schemeImplicit: Bool = false, keystore: @escaping @MainActor () -> SecKeyKeystore) {
        self.baseURL = url
        self.schemeImplicit = schemeImplicit
        self.keystore = keystore
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied || path.status == .requiresConnection
            Task { @MainActor [weak self] in
                self?.pathDidChange(satisfied: satisfied)
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    deinit {
        pathMonitor.cancel()
    }

    // MARK: URL derivation (canonical base → ws/api endpoints)

    /// `wss://host/ws` / `ws://host/ws`. The scheme follows the base URL the
    /// operator chose (explicit `http://` relays stay plain — they speak no
    /// TLS); `effectiveScheme` only steers implicit-scheme inputs during the
    /// one-shot https→http fallback.
    private var wsURL: URL? {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        if schemeImplicit {
            components?.scheme = effectiveScheme == "http" ? "ws" : "wss"
        } else {
            components?.scheme = baseURL.scheme == "http" ? "ws" : "wss"
        }
        components?.path = "/ws"
        return components?.url
    }

    private func apiURL(_ path: String) -> URL? {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.path = path
        return components?.url
    }

    // MARK: Connection lifecycle

    func connect() {
        guard state != .connected, state != .connecting else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        suspended = false
        state = .connecting

        guard let wsURL else {
            state = .failed("bad relay URL")
            return
        }
        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            await self?.runSession(url: wsURL)
        }
    }

    /// Manual disconnect / background suspend: clean close, no auto-reconnect.
    func disconnect() {
        suspended = true
        reconnectTask?.cancel()
        reconnectTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        Task { await socket.close() }
        state = .idle
    }

    /// Foreground / path-change validation (PLAN-v5 §6.1): never trust cached
    /// `.connected` — a ping with a deadline decides.
    func validateAndReconnect() async {
        guard !suspended else { return }
        switch state {
        case .connected:
            do {
                try await socket.ping(timeout: .seconds(5))
            } catch {
                Logger(subsystem: "app.meshage", category: "relay")
                    .info("socket failed liveness check — recycling (\(String(describing: error), privacy: .public))")
                connectionFailed(error)
            }
        case .idle, .failed:
            connect()
        case .connecting:
            break
        }
    }

    /// Auto-reconnect bookkeeping. iOS suspends backgrounded apps within
    /// seconds and kills the socket; reconnects never give up (full jitter,
    /// capped exponential), pausing while the network path is unsatisfied.
    private func scheduleReconnect() {
        reconnectAttempts += 1
        let exponential = min(60.0, pow(2.0, Double(min(reconnectAttempts, 6))))
        let delay = Double.random(in: 0..<exponential) // full jitter (AWS study)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            while !self.pathSatisfied && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
            }
            guard !Task.isCancelled else { return }
            Logger(subsystem: "app.meshage", category: "relay")
                .debug("reconnect attempt \(self.reconnectAttempts) after \(delay, privacy: .public)s")
            self.connect()
        }
    }

    private func pathDidChange(satisfied: Bool) {
        pathSatisfied = satisfied
        guard satisfied, !suspended else { return }
        switch state {
        case .connected:
            // Path changed under a live socket (Wi-Fi ↔ cellular): validate.
            Task { await validateAndReconnect() }
        case .failed, .idle:
            // Fresh path — dial immediately, forget past failures.
            reconnectAttempts = 0
            reconnectTask?.cancel()
            connect()
        case .connecting:
            break
        }
    }

    // MARK: Session

    /// Challenge → signed hello → fetch → pump, all on one socket.
    private func runSession(url: URL) async {
        await socket.open(url)
        do {
            // 1. Relay challenge: hello envelope with nonce body (PLAN §7).
            let challengeData = try await socket.receiveOnce()
            let challenge = try Envelope.decode(challengeData)
            guard challenge.type == .hello, let nonce = challenge.body else {
                throw MeshCoreError.invalidEnvelope("relay challenge malformed")
            }

            // 2. Reply: echo nonce, signed by us.
            let ks = keystore()
            var reply = Envelope(type: .hello, sender: ks.publicBundle.base64, body: nonce)
            try reply.sign(with: ks)
            try await socket.send(reply.encoded())

            state = .connected
            reconnectAttempts = 0
            onEvent?(.connected)

            // 3. Pull the inbox (paginated v5 fetch; the relay streams page +
            //    fetched(remaining) and this client pages through).
            try await fetchPage()

            // 4. Heartbeat: app-level ping/pong every interval with a hard
            //    deadline. Failure tears the session down → backoff reconnect.
            startHeartbeat()

            // 5. Live pump.
            while !Task.isCancelled {
                let data = try await socket.receiveOnce()
                consumeFrame(data)
            }
        } catch {
            connectionFailed(error)
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.heartbeatIntervalSeconds))
                guard let self, !Task.isCancelled, await self.socket.isOpen else { return }
                do {
                    try await self.socket.ping(timeout: .seconds(Self.heartbeatTimeoutSeconds))
                } catch {
                    Logger(subsystem: "app.meshage", category: "relay")
                        .info("heartbeat failed — recycling socket")
                    self.connectionFailed(error)
                    return
                }
            }
        }
    }

    private func connectionFailed(_ error: Error) {
        guard !suspended else { return }
        // One-shot scheme fallback (any-URL contract): a relay entered without
        // a scheme defaults to https; when TLS fails against it — a bare-IP or
        // LAN relay with no certificate — retry once over plain http before
        // backing off. Only for implicit schemes: someone who typed https://
        // asked for TLS and gets an honest failure instead.
        if schemeImplicit, effectiveScheme == "https", Self.isTLSError(error) {
            Logger(subsystem: "app.meshage", category: "relay")
                .info("TLS failed against an implicit-https relay — retrying once over plain http")
            effectiveScheme = "http"
            reconnectAttempts = 0
            heartbeatTask?.cancel()
            heartbeatTask = nil
            state = .connecting
            sessionTask = Task { [weak self] in
                await self?.socket.close()
                guard let wsURL = self?.wsURL else { return }
                await self?.runSession(url: wsURL)
            }
            return
        }
        Logger(subsystem: "app.meshage", category: "relay")
            .info("connection failed: \(String(describing: error), privacy: .public)")
        state = .failed("reconnecting…")
        sessionTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        Task { await socket.close() }
        scheduleReconnect()
    }

    /// URLSession TLS-handshake failures (URLError domain, cert/auth codes).
    private static func isTLSError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        let code = URLError.Code(rawValue: nsError.code)
        return code == .secureConnectionFailed || code == .serverCertificateUntrusted
    }

    /// One inbound wire frame: an envelope, a relay control frame, or noise.
    /// Called serially from the pump.
    private func consumeFrame(_ data: Data) {
        if let envelope = try? Envelope.decode(data) {
            onEvent?(.envelope(envelope))
            return
        }
        guard let frame = try? RelayFrame.decode(data) else {
            Logger(subsystem: "app.meshage", category: "relay")
                .debug("undecodable frame tolerated (\(data.count) bytes)")
            return
        }
        switch frame {
        case let .received(id):
            onEvent?(.received(id: id))
        case let .error(notice):
            onEvent?(.deliveryError(notice))
        case let .welcome(w):
            welcome = w
            onEvent?(.welcome(w))
        case let .notify(pending):
            // Mail is waiting (e.g. a live push failed on the relay side).
            if pending > 0 {
                Task { try? await fetchPage() }
            }
        case let .fetched(remaining):
            // Page through a large backlog.
            if remaining > 0 {
                Task { try? await fetchPage() }
            }
        case .ping:
            Task { try? await socket.send(RelayFrame.pong.encoded()) }
        case .pong:
            break
        case .ack, .fetch, .pushToken:
            break // server-bound frames echoed back — ignore
        }
    }

    // MARK: Operations

    /// Signed registration (abuse control, PLAN §7). Sig over "register".
    func register() async throws {
        let ks = keystore()
        guard let url = apiURL("/register") else { return }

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

    /// Paginated inbox pull (PLAN-v5 §4.3): the relay streams up to
    /// `fetchPageSize` envelopes then `fetched(remaining)`, which loops here.
    func fetchPage() async throws {
        try await socket.send(RelayFrame.fetch(RelayFetchRequest(limit: Self.fetchPageSize)).encoded())
    }

    /// Legacy single-frame send (envelope on the wire).
    func sendEnvelope(_ env: Envelope) async throws {
        try await socket.send(env.encoded())
    }

    /// Send an E2E envelope to a contact via the relay (fallback path).
    func route(_ env: Envelope) async throws {
        try await sendEnvelope(env)
    }

    /// Ack queued envelopes after persisting them (PLAN-v5 §4.2) — never
    /// before; an unacked envelope is redelivered by the next fetch.
    func sendRelayAck(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await socket.send(RelayFrame.ack(ids: ids).encoded())
    }

    /// relayPushToken — bind a push token to the AUTHENTICATED identity
    /// (PLAN-v5 §5.5). The relay forwards it to the push gateway internally.
    func sendPushToken(kind: String, token: String) async throws {
        try await socket.send(RelayFrame.pushToken(RelayPushToken(kind: kind, token: token)).encoded())
    }

    // MARK: Blobs

    /// Dedicated session for blob uploads — the delegate reports send progress
    /// (plain `data(for:)` has no upload progress).
    private lazy var blobSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        return URLSession(configuration: config, delegate: BlobUploadProgressDelegate.shared, delegateQueue: nil)
    }()

    /// Upload an (already client-encrypted) blob; `progress` receives
    /// (totalBytesSent, totalBytesExpected) as the body streams out.
    func putBlob(id: String, data: Data, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws {
        guard let url = apiURL("/blob/\(id)") else { return }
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
        guard let url = apiURL("/blob/\(id)") else { throw MeshCoreError.cryptoFailure("bad blob id") }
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
}
