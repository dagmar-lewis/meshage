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
    /// An application envelope arrived (live push, fetch stream or an
    /// ephemeral typing frame).
    case envelope(Envelope)
    /// relayReceived: the envelope is durably queued — this is "sent" (§4.1).
    case received(id: String)
    /// relayError with a ref: a specific envelope was rejected.
    case deliveryError(RelayErrorNotice)
    /// relayWelcome: heartbeat cadence, server time, features.
    case welcome(RelayWelcome)
    case connected
}

/// The relay's HTTP surface: signed registration and the blob store. The real
/// one speaks URLSession; tests drive the same client against an in-process
/// `RelayCore` hub with a stub that skips the sockets.
protocol RelayHTTP: Sendable {
    func register(baseURL: URL, keystore: any IdentityKeystore) async throws
    func putBlob(
        baseURL: URL, id: String, data: Data, recipient: IdentityPublicBundle,
        ttlSeconds: Int?, oneShot: Bool, keystore: any IdentityKeystore,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws
    func getBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws -> Data
    func ackBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws
}

/// Relay identity pins (trust on first use, PLAN-v5 §3), keyed by relay host.
protocol RelayPinStoring: Sendable {
    func pinned(host: String) -> IdentityPublicBundle?
    /// `nil` forgets the pin.
    func set(_ bundle: IdentityPublicBundle?, host: String)
}

struct UserDefaultsPinStore: RelayPinStoring {
    func pinned(host: String) -> IdentityPublicBundle? {
        UserDefaults.standard.string(forKey: Self.key(host)).flatMap(IdentityPublicBundle.init(base64:))
    }

    func set(_ bundle: IdentityPublicBundle?, host: String) {
        if let bundle {
            UserDefaults.standard.set(bundle.base64, forKey: Self.key(host))
        } else {
            UserDefaults.standard.removeObject(forKey: Self.key(host))
        }
    }

    private static func key(_ host: String) -> String { "relay.pin.\(host.lowercased())" }
}

/// Client for the one relay image (PLAN §7, reliability contract PLAN-v5 §6):
/// signed registration, challenge auth (pinned relay identity + proof of work
/// when demanded), heartbeat + validation + path-aware infinite jittered
/// reconnect, store-first confirmations, cursor-paginated fetch.
///
/// The connection lives behind a `RelayWire` (a `RelaySocket` in the app); this
/// class stays @MainActor so `@Published state` keeps working with the
/// existing UI. Frames are consumed serially on the main actor — decoding is
/// cheap; decryption and persistence run inside the async pipeline (GRDB work
/// hops off-main by itself).
@MainActor
final class RelayClient: ObservableObject {
    @Published private(set) var state: RelayConnectionState = .idle
    /// The relay's welcome frame, when it speaks v5 (nil from old relays).
    private(set) var welcome: RelayWelcome?
    /// `welcome.serverTimeMs` minus the local clock, in ms. Call staleness is
    /// judged on relay time so a phone with a wrong clock neither drops fresh
    /// offers as stale nor accepts week-old ones (PLAN-v5 §6.5). 0 = unknown.
    private(set) var serverTimeOffsetMs: Int64 = 0

    /// Event sink — set by MessageService.
    var onEvent: (@MainActor (RelayEvent) -> Void)?

    /// Canonical base URL — also the key `MessageService` groups clients by.
    let baseURL: URL
    /// True when the operator typed the relay WITHOUT a scheme (RelayURL
    /// normalized it to https) — enables the one-shot http fallback below.
    private let schemeImplicit: Bool
    /// "https" unless downgraded once after a TLS failure (bare-IP / LAN
    /// relays without certificates — the any-URL contract, PLAN-v5 §3).
    private var effectiveScheme = "https"
    private let keystore: @MainActor () -> any IdentityKeystore
    private let socket: any RelayWire
    private let http: any RelayHTTP
    private let pinStore: any RelayPinStoring

    private var sessionTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    /// Bumped on every connect: a late failure from a replaced session must
    /// not tear down its successor.
    private var sessionGeneration = 0
    private var reconnectAttempts = 0
    /// Set by manual `disconnect()`/`suspend()` — suppresses auto-reconnect.
    private var suspended = false
    /// Set when the relay failed its identity check (pinned key changed, or
    /// the signature went away). No reconnect until the user resets the pin.
    private(set) var halted = false
    /// Cursor for the next inbox page; nil = start at the oldest un-acked row.
    private var fetchCursor: String?
    private var refetchTask: Task<Void, Never>?
    private var pathSatisfied = true
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "app.meshage.path")

    static let fetchPageSize = 100
    static let heartbeatIntervalSeconds: UInt64 = 30
    static let heartbeatTimeoutSeconds: UInt64 = 10
    /// How long to wait before re-asking an inbox that still reports mail
    /// without handing any over (a write racing the page read).
    static let refetchDelay = Duration.milliseconds(750)
    /// Highest proof-of-work difficulty this client will solve (~4M hashes at
    /// 22). Anything beyond is a hostile or misconfigured relay: refuse and
    /// stop instead of grinding.
    static let maxPoWDifficulty = 22

    init(
        url: URL,
        schemeImplicit: Bool = false,
        keystore: @escaping @MainActor () -> any IdentityKeystore,
        wire: any RelayWire = RelaySocket(),
        http: any RelayHTTP = URLSessionRelayHTTP(),
        pinStore: any RelayPinStoring = UserDefaultsPinStore()
    ) {
        self.baseURL = url
        self.schemeImplicit = schemeImplicit
        self.keystore = keystore
        self.socket = wire
        self.http = http
        self.pinStore = pinStore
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

    // MARK: Connection lifecycle

    func connect() {
        guard !halted else { return }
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
        let generation = sessionGeneration + 1
        sessionGeneration = generation
        sessionTask = Task { [weak self] in
            await self?.runSession(url: wsURL, generation: generation)
        }
    }

    /// Manual disconnect / background suspend: clean close, no auto-reconnect.
    func disconnect() {
        suspended = true
        sessionGeneration += 1 // any running pump is now stale
        reconnectTask?.cancel()
        reconnectTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        refetchTask?.cancel()
        Task { await socket.close() }
        state = .idle
    }

    /// Forget the relay identity pin and reconnect — the user's explicit
    /// answer to "this relay changed its identity" (Settings → Relay).
    func resetPinAndReconnect() {
        pinStore.set(nil, host: baseURL.host ?? "")
        halted = false
        disconnect()
        reconnectAttempts = 0
        connect()
    }

    /// The pinned relay identity, when one was recorded on first contact.
    var pinnedRelay: IdentityPublicBundle? {
        pinStore.pinned(host: baseURL.host ?? "")
    }

    /// Foreground / path-change validation (PLAN-v5 §6.1): never trust cached
    /// `.connected` — a ping with a deadline decides.
    func validateAndReconnect() async {
        guard !suspended, !halted else { return }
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
            guard !Task.isCancelled, !self.halted else { return }
            Logger(subsystem: "app.meshage", category: "relay")
                .debug("reconnect attempt \(self.reconnectAttempts) after \(delay, privacy: .public)s")
            self.connect()
        }
    }

    private func pathDidChange(satisfied: Bool) {
        pathSatisfied = satisfied
        guard satisfied, !suspended, !halted else { return }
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

    /// Challenge → signed hello (+ proof of work) → fetch → pump, all on one
    /// socket.
    private func runSession(url: URL, generation: Int) async {
        // A replaced session may still hold the wire; take it over cleanly.
        await socket.close()
        await socket.open(url)
        fetchCursor = nil
        do {
            // 1. Relay challenge: hello envelope with nonce body (PLAN §7).
            let challengeData = try await socket.receiveOnce()
            try checkSession(generation)
            let challenge = try Envelope.decode(challengeData)
            guard challenge.type == .hello, let nonce = challenge.body else {
                throw MeshCoreError.invalidEnvelope("relay challenge malformed")
            }
            try verifyRelayIdentity(challenge)

            // 2. Reply: echo nonce, signed by us. A relay that demands proof
            //    of work gets a solution bound to this challenge + our
            //    identity (neither replayable nor precomputable).
            let ks = keystore()
            var powNonce: Data?
            if let difficulty = challenge.pow, difficulty > 0 {
                // A hostile or misconfigured relay must not be able to pin the
                // phone's CPU for minutes per connect attempt.
                guard difficulty <= Self.maxPoWDifficulty else {
                    throw RelayHandshakeError.powRejected
                }
                let subject = RelayHandshake.powSubject(for: ks.publicBundle)
                powNonce = try await Task.detached(priority: .userInitiated) {
                    try ProofOfWork.solve(challenge: nonce, subject: subject, difficulty: difficulty)
                }.value
            }
            var reply = RelayHandshake.hello(nonce: nonce, sender: ks.publicBundle, powNonce: powNonce)
            try reply.sign(with: ks)
            try checkSession(generation)
            try await socket.send(reply.encoded())

            state = .connected
            reconnectAttempts = 0
            onEvent?(.connected)

            // 3. Pull the inbox (cursor-paginated v5 fetch; the relay streams
            //    a page then `fetched(remaining, cursor)` — see consumeFrame).
            try await fetchPage()

            // 4. Heartbeat: app-level ping/pong every interval with a hard
            //    deadline. Failure tears the session down → backoff reconnect.
            startHeartbeat(generation: generation)

            // 5. Live pump.
            while !Task.isCancelled {
                let data = try await socket.receiveOnce()
                try checkSession(generation)
                consumeFrame(data)
            }
        } catch {
            guard generation == sessionGeneration, !Task.isCancelled else { return }
            connectionFailed(error)
        }
    }

    /// Throws when this session was replaced (`disconnect()` or a new
    /// `connect()`) while it was suspended on the wire.
    private func checkSession(_ generation: Int) throws {
        if generation != sessionGeneration || Task.isCancelled {
            throw CancellationError()
        }
    }

    /// TOFU (PLAN-v5 §3): a signed challenge is verified and its key pinned on
    /// first contact; afterwards the key must match. A downgrade to an
    /// unsigned challenge is refused once a pin exists — a plain-`ws://` relay
    /// gives no other assurance that it is still the same relay.
    private func verifyRelayIdentity(_ challenge: Envelope) throws {
        let host = baseURL.host ?? ""
        let pinned = pinStore.pinned(host: host)
        let bundle = try RelayHandshake.verifyChallenge(challenge, expectedNonce: nil, pinned: pinned)
        if let bundle {
            if pinned == nil {
                pinStore.set(bundle, host: host)
                Logger(subsystem: "app.meshage", category: "relay")
                    .info("pinned relay identity on first contact")
            } else if pinned != bundle {
                // Deliberate rotation proven by the signed `relayRotations`
                // chain; follow it and remember the new key.
                pinStore.set(bundle, host: host)
                Logger(subsystem: "app.meshage", category: "relay")
                    .info("followed relay identity rotation")
            }
            return
        }
        guard pinned == nil else {
            throw RelayHandshakeError.unsignedWithPin
        }
    }

    private func startHeartbeat(generation: Int) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.heartbeatIntervalSeconds))
                guard let self, !Task.isCancelled, generation == self.sessionGeneration,
                      await self.socket.isOpen else { return }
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
        guard !suspended, !halted else { return }
        // Only a live (or connecting) session reports failure; a stale pump
        // unwinding after its replacement must not schedule a second reconnect.
        switch state {
        case .connected, .connecting: break
        case .idle, .failed: return
        }

        // The relay is not who it said it was: stop, and say so. Auto-retry
        // would only re-fail (or, worse, re-pin after a reset the user never
        // chose); the user decides in Settings.
        if let handshakeError = error as? RelayHandshakeError,
           handshakeError == .identityChanged || handshakeError == .unsignedWithPin
            || handshakeError == .signatureInvalid || handshakeError == .powRejected {
            halt(handshakeError)
            return
        }

        // One-shot scheme fallback (any-URL contract): a relay entered without
        // a scheme defaults to https; when TLS fails against it — a bare-IP or
        // LAN relay with no certificate — retry once over plain http before
        // backing off. Only for implicit schemes, and only for hosts that are
        // plainly local (private ranges, link-local, `*.local`): someone who
        // typed https:// asked for TLS, and a public name without a valid
        // certificate is an error worth showing rather than silently
        // downgrading past.
        if schemeImplicit, effectiveScheme == "https", Self.isTLSError(error),
           Self.isPlainHTTPFallbackAllowed(baseURL.host) {
            Logger(subsystem: "app.meshage", category: "relay")
                .info("TLS failed against a local implicit-https relay — retrying once over plain http")
            effectiveScheme = "http"
            heartbeatTask?.cancel()
            heartbeatTask = nil
            state = .failed("falling back to http")
            scheduleReconnectNow()
            return
        }
        Logger(subsystem: "app.meshage", category: "relay")
            .info("connection failed: \(String(describing: error), privacy: .public)")
        let reason = (error as? RelayHandshakeError)?.errorDescription
            ?? (schemeImplicit && Self.isTLSError(error)
                ? "TLS failed — this relay has no valid certificate. Enter it as http://… to use it without TLS."
                : nil)
            ?? "reconnecting…"
        state = .failed(reason)
        sessionTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        Task { await socket.close() }
        scheduleReconnect()
    }

    private func halt(_ error: RelayHandshakeError) {
        Logger(subsystem: "app.meshage", category: "relay")
            .error("relay identity check failed: \(error.errorDescription ?? "unknown", privacy: .public)")
        halted = true
        state = .failed(error.errorDescription ?? "relay identity changed")
        sessionTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        Task { await socket.close() }
    }

    /// Reconnect without backoff (the fallback dial is a fresh attempt).
    private func scheduleReconnectNow() {
        sessionTask = nil
        Task { await socket.close() }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !self.halted, !self.suspended else { return }
            self.connect()
        }
    }

    /// URLSession TLS-handshake failures (URLError domain, cert/auth codes).
    private static func isTLSError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        let code = URLError.Code(rawValue: nsError.code)
        return code == .secureConnectionFailed || code == .serverCertificateUntrusted
    }

    /// Hosts where a plain-http fallback is a reasonable reading of an
    /// implicit-scheme relay: loopback, RFC 1918 / link-local / CGNAT (Tailscale)
    /// addresses, and local-only names.
    static func isPlainHTTPFallbackAllowed(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") || lower.hasSuffix(".lan")
            || lower.hasSuffix(".home.arpa") || lower.hasSuffix(".internal") {
            return true
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, lower, &v4) == 1 {
            let bytes = withUnsafeBytes(of: &v4) { Array($0.prefix(4)) }
            guard bytes.count == 4 else { return false }
            let (a, b) = (bytes[0], bytes[1])
            if a == 10 || a == 127 { return true }                       // private, loopback
            if a == 172 && (16...31).contains(b) { return true }          // private
            if a == 192 && b == 168 { return true }                       // private
            if a == 169 && b == 254 { return true }                       // link-local
            if a == 100 && (64...127).contains(b) { return true }         // CGNAT / Tailscale
            return false
        }
        var v6 = in6_addr()
        let bare = lower.hasPrefix("[") ? String(lower.dropFirst().dropLast()) : lower
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0.prefix(16)) }
            guard bytes.count == 16 else { return false }
            if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return true } // link-local
            if (bytes[0] & 0xfe) == 0xfc { return true }                     // unique local
            if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }  // loopback ::1
            return false
        }
        return false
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
            // Connection-level rejections (bad hello, banned, no proof of
            // work): the relay closes the socket next — fail now instead of
            // waiting for the close, and skip the per-message pipeline.
            if notice.ref == nil, notice.knownCode == .auth || notice.knownCode == .pow {
                connectionFailed(MeshCoreError.invalidEnvelope("relay refused the handshake: \(notice.detail ?? notice.code)"))
                return
            }
            onEvent?(.deliveryError(notice))
        case let .welcome(w):
            welcome = w
            serverTimeOffsetMs = w.serverTimeMs - Int64(Date().timeIntervalSince1970 * 1000)
            onEvent?(.welcome(w))
        case let .notify(pending):
            // Mail is waiting (e.g. a live push failed on the relay side).
            if pending > 0 {
                Task { try? await fetchPage() }
            }
        case let .fetched(remaining, cursor):
            // Cursor-paginated (PLAN-v5 §4.3): a cursor means "here is more,
            // continue after it" — ask for the next page right away. No
            // cursor + mail still pending means the page ended before a
            // concurrent write became visible: re-ask shortly. The cursor
            // resets so the next sweep starts from the oldest un-acked row.
            if let cursor {
                fetchCursor = cursor
                Task { try? await fetchPage() }
            } else {
                fetchCursor = nil
                if remaining > 0 { scheduleRefetch() }
            }
        case let .ephemeral(_, data):
            // Live-only typing frame carrying a signed `.typing` envelope.
            if let envelope = try? Envelope.decode(data) {
                onEvent?(.envelope(envelope))
            }
        case .ping:
            Task { try? await socket.send(RelayFrame.pong.encoded()) }
        case .pong:
            break
        case .statusResult(_), .reportAck(_):
            break // app-requested relay queries — no UI surface yet
        case .ack, .fetch, .pushToken, .block, .unblock,
             .status, .batch, .allow, .unallow, .pushPrefs, .report:
            break // server-bound frames echoed back — ignore
        }
    }

    private func scheduleRefetch() {
        guard refetchTask == nil else { return }
        refetchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.refetchDelay)
            guard let self, !Task.isCancelled else { return }
            self.refetchTask = nil
            guard self.state == .connected else { return }
            try? await self.fetchPage()
        }
    }

    // MARK: Operations

    /// Signed registration (abuse control, PLAN §7). A v5 relay also
    /// registers on the signed hello; this keeps old relays working.
    func register() async throws {
        try await http.register(baseURL: baseURL, keystore: keystore())
    }

    /// Pull one inbox page starting after the last cursor (PLAN-v5 §4.3).
    func fetchPage() async throws {
        let request = RelayFetchRequest(limit: Self.fetchPageSize, cursor: fetchCursor)
        try await socket.send(RelayFrame.fetch(request).encoded())
    }

    /// Legacy single-frame send (envelope on the wire).
    func sendEnvelope(_ env: Envelope) async throws {
        try await socket.send(env.encoded())
    }

    /// Send an E2E envelope to a contact via the relay (fallback path).
    func route(_ env: Envelope) async throws {
        try await sendEnvelope(env)
    }

    /// Live-only envelope (typing): forwarded when the recipient is online,
    /// never stored, never pushed (PLAN-v5 §4.3).
    func sendEphemeral(_ env: Envelope) async throws {
        guard let to = env.to else { throw MeshCoreError.invalidEnvelope("ephemeral envelope has no recipient") }
        try await socket.send(RelayFrame.ephemeral(to: to, data: env.encoded()).encoded())
    }

    /// Tell the relay to drop a sender's mail at the door (the sender still
    /// sees a normal durable confirmation, so it cannot learn it is blocked).
    func sendBlock(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await socket.send(RelayFrame.block(ids: ids).encoded())
    }

    func sendUnblock(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await socket.send(RelayFrame.unblock(ids: ids).encoded())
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

    /// Upload an (already client-encrypted) blob; `progress` receives
    /// (totalBytesSent, totalBytesExpected) as the body streams out.
    /// The v2 upload is content-bound to the recipient, ciphertext SHA-256,
    /// optional TTL and one-shot flag.
    func putBlob(
        id: String,
        data: Data,
        recipient: IdentityPublicBundle,
        ttlSeconds: Int? = nil,
        oneShot: Bool = false,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        try await http.putBlob(
            baseURL: baseURL, id: id, data: data, recipient: recipient,
            ttlSeconds: ttlSeconds, oneShot: oneShot, keystore: keystore(), progress: progress
        )
    }

    func getBlob(id: String) async throws -> Data {
        try await http.getBlob(baseURL: baseURL, id: id, keystore: keystore())
    }

    /// Tell the relay the recipient persisted the blob (safe to delete now).
    func ackBlob(id: String) async throws {
        try await http.ackBlob(baseURL: baseURL, id: id, keystore: keystore())
    }

    /// Publish the contact routing IDs this device trusts (unknown-sender
    /// quarantine gate). Empty still marks the allowlist synced for this relay.
    func sendAllow(_ ids: [String]) async throws {
        try await socket.send(RelayFrame.allow(ids: ids).encoded())
    }

    func sendUnallow(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await socket.send(RelayFrame.unallow(ids: ids).encoded())
    }

    /// Sync alert-push mute preferences with the relay. VoIP calls ignore this.
    func sendPushPrefs(_ prefs: RelayPushPrefs) async throws {
        try await socket.send(RelayFrame.pushPrefs(prefs).encoded())
    }

    /// Report an abusive sender (signed by this identity on the socket).
    func sendReport(_ report: RelayReportRequest) async throws {
        try await socket.send(RelayFrame.report(report).encoded())
    }

    /// Route several signed envelopes in one frame; each still gets its own
    /// relayReceived / relayError frame from the relay.
    func sendBatch(_ envelopes: [Envelope]) async throws {
        guard !envelopes.isEmpty else { return }
        let payloads = try envelopes.map { try $0.encoded() }
        try await socket.send(RelayFrame.batch(payloads).encoded())
    }

    /// Ask the relay for sender-scoped delivery states (queued/acked/expired/evicted).
    func sendStatus(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await socket.send(RelayFrame.status(RelayStatusRequest(ids: ids)).encoded())
    }
}

/// `RelayHTTP` over URLSession.
struct URLSessionRelayHTTP: RelayHTTP {
    func register(baseURL: URL, keystore: any IdentityKeystore) async throws {
        guard let url = Self.apiURL(baseURL, "/register") else { return }

        let sig = try keystore.sign(Data("register".utf8))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "pub": keystore.publicBundle.base64,
            "sig": sig.base64EncodedString(),
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MeshCoreError.cryptoFailure("registration rejected")
        }
        _ = data
    }

    /// Dedicated session for blob uploads — the delegate reports send progress
    /// (plain `data(for:)` has no upload progress).
    private static let blobSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        return URLSession(configuration: config, delegate: RelayClient.BlobUploadProgressDelegate.shared, delegateQueue: nil)
    }()

    func putBlob(
        baseURL: URL, id: String, data: Data, recipient: IdentityPublicBundle,
        ttlSeconds: Int?, oneShot: Bool, keystore: any IdentityKeystore,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        guard let url = Self.apiURL(baseURL, "/blob/\(id)") else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(keystore.publicBundle.base64, forHTTPHeaderField: "X-Chat-Sender")
        request.setValue(recipient.base64, forHTTPHeaderField: "X-Chat-Recipient")
        let sha = Hashing.sha256Hex(data)
        request.setValue(sha, forHTTPHeaderField: "X-Chat-Content-SHA256")
        let recipientID = Fingerprint.routingID(for: recipient)
        let message = "PUT:\(id):\(sha):\(recipientID):\(ttlSeconds ?? 0):\(oneShot ? 1 : 0)"
        let sig = try keystore.sign(Data(message.utf8))
        request.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-Chat-Sig")
        if let ttlSeconds { request.setValue(String(ttlSeconds), forHTTPHeaderField: "X-Chat-TTL") }
        if oneShot { request.setValue("1", forHTTPHeaderField: "X-Chat-One-Shot") }

        Logger(subsystem: "app.meshage", category: "send")
            .info("blob PUT starting (\(data.count, privacy: .public) bytes ciphertext)")

        // Upload from a file so URLSession streams with progress callbacks.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshage-blob-\(id)")
        try data.write(to: tmp, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmp) }

        if let progress {
            RelayClient.BlobUploadProgressDelegate.shared.register(handler: progress, for: url)
        }
        let (_, response) = try await Self.blobSession.upload(for: request, fromFile: tmp)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Logger(subsystem: "app.meshage", category: "send")
                .error("blob upload rejected, status \(status, privacy: .public)")
            throw MeshCoreError.cryptoFailure("blob upload rejected")
        }
    }

    func getBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws -> Data {
        guard let url = Self.apiURL(baseURL, "/blob/\(id)") else { throw MeshCoreError.cryptoFailure("bad blob id") }
        var request = URLRequest(url: url)
        request.setValue(keystore.publicBundle.base64, forHTTPHeaderField: "X-Chat-Sender")
        let sig = try keystore.sign(Data("GET:\(id)".utf8))
        request.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-Chat-Sig")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MeshCoreError.cryptoFailure("blob not found")
        }
        return data
    }

    func ackBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws {
        guard let url = Self.apiURL(baseURL, "/blob/\(id)/ack") else { throw MeshCoreError.cryptoFailure("bad blob id") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(keystore.publicBundle.base64, forHTTPHeaderField: "X-Chat-Sender")
        let sig = try keystore.sign(Data("ACK:\(id)".utf8))
        request.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-Chat-Sig")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MeshCoreError.cryptoFailure("blob ack rejected")
        }
    }

    private static func apiURL(_ baseURL: URL, _ path: String) -> URL? {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.path = path
        return components?.url
    }
}

extension RelayClient {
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
