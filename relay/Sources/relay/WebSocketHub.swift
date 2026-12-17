import MeshCore
import Foundation
import Logging

/// Transport-agnostic handle for one connected WebSocket client. The Vapor
/// controller adapts `Vapor.WebSocket` to this; tests use in-memory doubles,
/// so the whole hub protocol is testable at actor level (no sockets).
protocol ClientSocket: AnyObject, Sendable {
    /// Stable identity for session bookkeeping.
    var connectionID: String { get }
    /// Human-readable peer label (IP or "unknown") for per-IP rate limiting.
    var peer: String { get }
    /// Send raw wire bytes (one JSON envelope or relay error frame). Throws
    /// when the write fails or times out — callers treat the session as dead.
    /// Fire-and-forget writes hid dead sockets from routing.
    func send(_ data: Data) async throws
    /// Close the connection.
    func close() async
}

/// Relay-only error frames (PLAN §7): plain JSON
/// `{"relayError":"<code>","detail":"..."}`, distinct from MeshCore envelopes
/// so clients can treat them as per-message or fatal-connection errors.
enum RelayErrorFrame: String, Sendable {
    case auth
    case badEnvelope = "bad-envelope"
    case badSignature = "bad-sig"
    case badRecipient = "bad-recipient"
    case unsupportedType = "unsupported-type"
    case quota
    case rate
    case tooLarge = "too-large"
    case alreadyAuthed = "already-authed"

    /// Wire frame (flat, backwards compatible — see `RelayErrorNotice`): old
    /// clients parse `relayError` + `detail`; new clients also get `ref` and
    /// `retryAfterMs` so errors map back to a message and a retry delay.
    func frame(ref: String? = nil, retryAfterMs: Int? = nil, detail: String = "") -> RelayFrame {
        .error(RelayErrorNotice(
            code: rawValue,
            ref: ref,
            detail: detail.isEmpty ? nil : detail,
            retryAfterMs: retryAfterMs
        ))
    }
}

/// One connected client, pre- or post-authentication.
struct WSSession: Sendable {
    let socket: any ClientSocket
    /// IP label for per-IP rate limiting.
    let ip: String
    /// Challenge body sent at accept — the client's hello must echo it signed.
    let challenge: Data
    /// Set after a valid signed hello: the sender's routing ID (64-char hex).
    var routingID: String?
    /// Cancelled once the signed hello authenticates (PLAN §7 auth deadline);
    /// unauthenticated sockets used to sit in the session table forever.
    var authDeadline: Task<Void, Never>?
}

/// The relay's WebSocket brain (PLAN §7): challenge authentication, envelope
/// routing, inbox fetch/ack, quota and rate enforcement, live push.
///
/// Transport-agnostic: routes and tests drive it with `ClientSocket` handles.
/// The relay NEVER modifies routed envelopes and NEVER stores plaintext
/// (bodies are ciphertext — PLAN §5/§7).
actor WebSocketHub {
    private let inbox: InboxStore
    private let registrations: RegistrationStore
    /// Coarse per-IP backstop (all clients behind one proxy share it).
    private let limiter: RateLimiter
    /// Per-identity message bucket — the real post-auth limit, because many
    /// people can share one proxy IP (carrier NAT, Caddy, Funnel).
    private let identityLimiter: RateLimiter
    /// Per-identity fetch/ack bucket — catch-up drains must not starve behind
    /// the message bucket.
    private let fetchLimiter: RateLimiter
    private let push: PushNotifying
    private let config: RelayConfig
    private let logger: Logger

    private var sessions: [String: WSSession] = [:]
    private var byRoutingID: [String: String] = [:]
    /// Last push-gateway wake per recipient (push coalescing).
    private var lastPushAt: [String: Date] = [:]

    init(
        inbox: InboxStore,
        registrations: RegistrationStore,
        limiter: RateLimiter,
        push: PushNotifying,
        config: RelayConfig,
        logger: Logger
    ) {
        self.inbox = inbox
        self.registrations = registrations
        self.limiter = limiter
        self.identityLimiter = RateLimiter(
            capacity: config.identityMessageBurst,
            refillPerSecond: config.identityMessageRefillPerSecond
        )
        self.fetchLimiter = RateLimiter(perMinute: config.identityFetchPerMinute)
        self.push = push
        self.config = config
        self.logger = logger
    }

    // MARK: Lifecycle

    /// Register a fresh connection and send the signed-hello challenge:
    /// `Envelope(type: .hello, body: <32 random bytes as hex>)` (PLAN §7).
    /// Arms the auth deadline (`RELAY_AUTH_TIMEOUT_SECONDS`) so sockets that
    /// never complete the handshake are closed instead of leaking.
    func accept(socket: any ClientSocket) async {
        let nonce = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let hex = Data(nonce).hexString
        let challenge = Envelope(type: .hello, body: Data(hex.utf8))
        sessions[socket.connectionID] = WSSession(
            socket: socket,
            ip: socket.peer,
            challenge: challenge.body ?? Data(),
            routingID: nil,
            authDeadline: nil
        )
        if config.authTimeoutSeconds > 0 {
            let deadline = config.authTimeoutSeconds
            sessions[socket.connectionID]?.authDeadline = Task {
                try? await Task.sleep(for: .seconds(deadline))
                guard !Task.isCancelled else { return }
                await self.evictUnauthenticated(socket.connectionID)
            }
        }
        if let data = try? challenge.encoded() {
            try? await socket.send(data)
        }
    }

    /// Close a connection that never completed the signed-hello handshake.
    private func evictUnauthenticated(_ connectionID: String) async {
        guard let session = sessions.removeValue(forKey: connectionID),
              session.routingID == nil else { return }
        if let routingID = session.routingID, byRoutingID[routingID] == connectionID {
            byRoutingID.removeValue(forKey: routingID)
        }
        logger.debug("closing socket past auth deadline", metadata: ["connectionID": .string(connectionID)])
        try? await session.socket.send(RelayErrorFrame.auth.frame(detail: "authentication deadline exceeded").encoded())
        await session.socket.close()
    }

    /// Drop a connection and its routing entry.
    func disconnect(socket: any ClientSocket) async {
        guard let session = sessions.removeValue(forKey: socket.connectionID) else { return }
        session.authDeadline?.cancel()
        if let routingID = session.routingID, byRoutingID[routingID] == socket.connectionID {
            byRoutingID.removeValue(forKey: routingID)
        }
    }

    /// Handle one raw client frame (one JSON message per WebSocket frame).
    /// Application envelopes are tried first; MeshCore relay control frames
    /// (`relayAck`, `relayFetch`, `relayPing`, …) are second; anything else is
    /// a malformed frame.
    func handleFrame(_ frame: Data, from socket: any ClientSocket) async {
        guard let session = sessions[socket.connectionID] else { return } // unknown/closed socket
        guard frame.count <= config.maxMessageBytes else {
            await sendError(socket, .tooLarge, detail: "frame exceeds RELAY_MAX_MESSAGE_BYTES")
            return
        }
        let envelope: Envelope?
        do {
            envelope = try Envelope.decode(frame)
        } catch {
            envelope = nil
        }
        if let envelope {
            if session.routingID == nil {
                await authenticate(envelope, session: session)
            } else {
                await handleAuthenticated(envelope, raw: frame, session: session)
            }
            return
        }
        let relayFrame: RelayFrame?
        do {
            relayFrame = try RelayFrame.decode(frame)
        } catch {
            relayFrame = nil
        }
        if let relayFrame {
            await handleRelayFrame(relayFrame, session: session)
            return
        }
        await sendError(socket, .badEnvelope, detail: "frame is neither an envelope nor a relay control frame")
    }

    // MARK: Inspection (observability + tests)

    func authedRoutingID(for socket: any ClientSocket) -> String? {
        sessions[socket.connectionID]?.routingID
    }

    func connectedRoutingIDs() -> [String] {
        Array(byRoutingID.keys).sorted()
    }

    func sessionCount() -> Int {
        sessions.count
    }

    // MARK: Relay control frames (PLAN-v5 §4.3)

    private func handleRelayFrame(_ frame: RelayFrame, session: WSSession) async {
        let socket = session.socket
        guard let senderRoutingID = session.routingID else {
            // Control frames require an authenticated connection, like envelopes.
            await sendError(socket, .auth)
            return
        }
        switch frame {
        case .welcome, .received, .error, .notify, .fetched:
            // Server → client only; a client sending these is misbehaving.
            await sendError(socket, .unsupportedType, detail: "relay frame is server-to-client only")

        case .ack(let ids):
            _ = await inbox.ack(routingID: senderRoutingID, envelopeIDs: ids)

        case .fetch(let request):
            guard await fetchLimiter.allow(senderRoutingID) else {
                await sendError(socket, .rate, ref: nil, retryAfterMs: 5_000)
                return
            }
            let queued = await inbox.fetchAll(routingID: senderRoutingID)
            let page = request.limit > 0 ? Array(queued.prefix(request.limit)) : queued
            for queuedEnvelope in page {
                guard let data = try? queuedEnvelope.encoded() else { continue }
                do {
                    try await socket.send(data)
                } catch {
                    logger.debug("fetch interrupted by failed write", metadata: ["error": "\(error)"])
                    return
                }
            }
            // Cursor-based resumption is P3; P1 pages once with prefix() and
            // reports everything left as remaining.
            let remaining = max(0, queued.count - page.count)
            if let data = try? RelayFrame.fetched(remaining: remaining).encoded() {
                try? await socket.send(data)
            }

        case .pushToken(let token):
            // Binding is authenticated: a connection may only register tokens
            // for its own identity (previously anyone could register for any
            // routing ID at the gateway).
            await push.registerToken(routingID: senderRoutingID, token: token)

        case .ping:
            if let data = try? RelayFrame.pong.encoded() {
                try? await socket.send(data)
            }

        case .pong:
            break // liveness is enforced by the WebSocket-layer heartbeat
        }
    }

    // MARK: Handshake

    /// Challenge → signed hello. The signature covers `signingBytes()` which
    /// includes the echoed nonce body, proving possession of the identity key.
    /// On success the connection is authenticated as
    /// `Fingerprint.routingID(for:)`; on failure an "auth" relay error is sent
    /// and the socket is closed.
    private func authenticate(_ envelope: Envelope, session: WSSession) async {
        let socket = session.socket
        let fail: () async -> Void = {
            await self.sendError(socket, .auth)
            self.sessions.removeValue(forKey: socket.connectionID)
            await socket.close()
        }
        guard envelope.type == .hello,
              let bundle = envelope.senderBundle,
              envelope.body == session.challenge,
              envelope.verifySignature(),
              !Fingerprint.routingID(for: bundle).isEmpty else {
            await fail()
            return
        }
        let routingID = Fingerprint.routingID(for: bundle)
        // A signed hello is a signed proof of key possession, so it doubles as
        // registration (PLAN §7: signed registration by identity key) — this
        // also creates the counter record the daily message cap needs.
        do {
            _ = try await registrations.register(bundle)
        } catch {
            logger.error("registration during hello failed", metadata: ["error": "\(error)"])
        }
        sessions[socket.connectionID]?.routingID = routingID
        sessions[socket.connectionID]?.authDeadline?.cancel()
        // Last connection wins for live delivery; earlier sockets stay open.
        byRoutingID[routingID] = socket.connectionID
        logger.debug("client authenticated", metadata: ["routingID": .string(routingID)])
        // Welcome the v5 client: heartbeat cadence, server time (call
        // staleness), features, and ICE servers with fresh TURN credentials —
        // the one-URL contract (PLAN-v5 §3). Old clients tolerate the
        // unknown frame and keep working.
        if let data = try? RelayFrame.welcome(buildWelcome()).encoded() {
            try? await socket.send(data)
        }
    }

    /// The post-auth welcome (PLAN-v5 §4.3).
    private func buildWelcome() -> RelayWelcome {
        var features: [String] = ["pagination"]
        var iceServers: [RelayICEServer]?
        if config.pushGatewayURL?.isEmpty == false {
            features.append("push")
        }
        if let host = config.publicHost {
            var servers = [RelayICEServer(urls: ["stun:\(host):3478"])]
            if let secret = config.turnSecret {
                let minted = TURNCredentials.mint(secret: secret, ttl: TimeInterval(config.turnTTLSeconds))
                servers.append(RelayICEServer(
                    urls: ["turn:\(host):3478?transport=udp", "turn:\(host):3478?transport=tcp"],
                    username: minted.username,
                    credential: minted.credential
                ))
                features.append("turn")
            }
            iceServers = servers
        }
        return RelayWelcome(
            heartbeatIntervalMs: config.heartbeatIntervalSeconds * 1000,
            serverTimeMs: Int64(Date().timeIntervalSince1970 * 1000),
            features: features,
            iceServers: iceServers
        )
    }

    // MARK: Authenticated protocol

    private func handleAuthenticated(_ envelope: Envelope, raw: Data, session: WSSession) async {
        guard let senderRoutingID = session.routingID else { return }
        let socket = session.socket
        switch envelope.type {
        case .hello:
            await sendError(socket, .alreadyAuthed, detail: "connection already authenticated")

        case .receipt, .typing:
            // typing is ephemeral direct-transport-only. Routed receipts ARE
            // relayed since PLAN-v5 §6.3 (sealed, opaque) — typing stays
            // rejected because a queued typing indicator is meaningless.
            if envelope.type == .receipt {
                await route(envelope, raw: raw, senderRoutingID: senderRoutingID, socket: socket)
            } else {
                await sendError(socket, .unsupportedType, detail: "typing is direct-transport-only")
            }

        case .ack:
            // Bare ack = inbox deletion for the fetch-then-ack pull model.
            // A routed ack (with `to`) would mean relaying transport acks —
            // direct-transport-only per PLAN §5.
            if envelope.to == nil, !envelope.id.isEmpty {
                _ = await inbox.ack(routingID: senderRoutingID, envelopeID: envelope.id)
            } else {
                await sendError(socket, .unsupportedType, detail: "routed acks are direct-transport-only")
            }

        case .fetch:
            // Stream ALL queued envelopes verbatim, then the "done" sentinel
            // (legacy fetch — new clients use relayFetch with a page limit).
            // Envelopes remain queued until acked (PLAN §7).
            guard await fetchLimiter.allow(senderRoutingID) else {
                await sendError(socket, .rate, retryAfterMs: 5_000)
                return
            }
            let queued = await inbox.fetchAll(routingID: senderRoutingID)
            for queuedEnvelope in queued {
                guard let data = try? queuedEnvelope.encoded() else { continue }
                do {
                    try await socket.send(data)
                } catch {
                    logger.debug("fetch interrupted by failed write", metadata: ["error": "\(error)"])
                    return
                }
            }
            let sentinel = Envelope(type: .fetch, body: Data("done".utf8))
            if let data = try? sentinel.encoded() {
                try? await socket.send(data)
            }

        case .msg, .chunk, .endpoints, .call, .receipt:
            await route(envelope, raw: raw, senderRoutingID: senderRoutingID, socket: socket)
        }
    }

    /// Route one msg/chunk/endpoints/call envelope: verify signature, enforce
    /// limits, STORE FIRST, confirm durability to the sender, deliver live to
    /// a connected recipient, and coalesce a push when nothing was delivered
    /// live (PLAN-v5 §4.2). Call signaling (M6) rides the same opaque-
    /// ciphertext path — relays never learn it is a call, only its size.
    private func route(
        _ envelope: Envelope,
        raw: Data,
        senderRoutingID: String,
        socket: any ClientSocket
    ) async {
        let envelopeID = envelope.id
        // Abuse controls (PLAN §12): per-identity bucket first (clients behind
        // one proxy share an IP, so IP buckets only backstop), coarse per-IP
        // limiter, then signature, then the per-identity daily cap.
        guard await identityLimiter.allow(senderRoutingID) else {
            await sendError(socket, .rate, ref: envelopeID, retryAfterMs: 2_000, detail: "identity message bucket empty")
            return
        }
        guard await limiter.allow(socket.peer) else {
            await sendError(socket, .rate, ref: envelopeID, retryAfterMs: 5_000, detail: "per-IP backstop")
            return
        }
        guard envelope.verifySignature() else {
            await sendError(socket, .badSignature, ref: envelopeID, detail: "unsigned or invalid envelope dropped")
            return
        }
        guard await registrations.recordMessage(senderRoutingID, dailyLimit: config.dailyMessageLimit) else {
            await sendError(socket, .rate, ref: envelopeID, detail: "daily message limit reached")
            return
        }
        guard let recipientBundle = envelope.to.flatMap(IdentityPublicBundle.init(base64:)),
              !Fingerprint.routingID(for: recipientBundle).isEmpty else {
            await sendError(socket, .badRecipient, ref: envelopeID, detail: "recipient bundle malformed")
            return
        }
        let recipient = Fingerprint.routingID(for: recipientBundle)

        // 1. STORE FIRST. A dead recipient socket can no longer lose the
        //    envelope — it stays queued until the recipient acks it after
        //    persisting (envelope-id idempotent, so sender retries are safe).
        let inserted: Bool
        do {
            inserted = try await inbox.enqueue(
                routingID: recipient,
                envelope: envelope,
                maxInbox: config.maxInbox
            )
        } catch InboxError.quotaExceeded {
            await sendError(socket, .quota, ref: envelopeID, retryAfterMs: 60_000, detail: "recipient inbox full")
            return
        } catch {
            logger.error("inbox enqueue failed", metadata: ["error": "\(error)"])
            await sendError(socket, .badEnvelope, ref: envelopeID, detail: "could not queue envelope")
            return
        }

        // 2. Confirm durability to the sender — this, not the socket write,
        //    is what flips the client's bubble to "sent" (PLAN-v5 §4.1).
        if let frame = try? RelayFrame.received(id: envelopeID).encoded() {
            try? await socket.send(frame)
        }

        // 3. Live push. On a failed write the envelope is already stored;
        //    the recipient drains it on reconnect, and the push hook fires.
        var deliveredLive = false
        if let targetSessionID = byRoutingID[recipient], let target = sessions[targetSessionID] {
            logger.debug("routing envelope live", metadata: [
                "type": .string(envelope.type.rawValue),
                "from": .string(String(senderRoutingID.prefix(16))),
                "to": .string(String(recipient.prefix(16))),
            ])
            do {
                try await target.socket.send(raw)
                deliveredLive = true
            } catch {
                logger.debug("live write failed; envelope remains queued", metadata: [
                    "error": "\(error)",
                    "to": .string(String(recipient.prefix(16))),
                ])
            }
        }

        // 4. Coalesced push: at most one wake per window per recipient, and
        //    only when nothing reached the device live (PLAN-v5 §5.5).
        if !deliveredLive, inserted {
            let now = Date()
            let lastPush = lastPushAt[recipient]
            let depth = await inbox.count(routingID: recipient)
            let isOnlyMail = depth <= 1
            let windowElapsed = lastPush.map { now.timeIntervalSince($0) >= Double(config.pushCoalesceSeconds) } ?? true
            if isOnlyMail || windowElapsed {
                lastPushAt[recipient] = now
                await push.notifyOffline(routingID: recipient, kind: envelope.type == .call ? .voip : .alert)
            }
        }
    }

    private func sendError(
        _ socket: any ClientSocket,
        _ code: RelayErrorFrame,
        ref: String? = nil,
        retryAfterMs: Int? = nil,
        detail: String = ""
    ) async {
        if let data = try? code.frame(ref: ref, retryAfterMs: retryAfterMs, detail: detail).encoded() {
            try? await socket.send(data)
        }
    }
}
