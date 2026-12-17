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

    func data(detail: String = "") -> Data {
        struct Frame: Codable {
            let relayError: String
            let detail: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(Frame(relayError: rawValue, detail: detail))) ?? Data()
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
    private let limiter: RateLimiter
    private let push: PushNotifying
    private let config: RelayConfig
    private let logger: Logger

    private var sessions: [String: WSSession] = [:]
    private var byRoutingID: [String: String] = [:]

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
        try? await session.socket.send(RelayErrorFrame.auth.data(detail: "authentication deadline exceeded"))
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

    /// Handle one raw client frame (one JSON envelope per WebSocket message).
    func handleFrame(_ frame: Data, from socket: any ClientSocket) async {
        guard let session = sessions[socket.connectionID] else { return } // unknown/closed socket
        guard frame.count <= config.maxMessageBytes else {
            await sendError(socket, .tooLarge, detail: "frame exceeds RELAY_MAX_MESSAGE_BYTES")
            return
        }
        let envelope: Envelope
        do {
            envelope = try Envelope.decode(frame)
        } catch {
            await sendError(socket, .badEnvelope, detail: "\(error.localizedDescription)")
            return
        }
        if session.routingID == nil {
            await authenticate(envelope, session: session)
        } else {
            await handleAuthenticated(envelope, raw: frame, session: session)
        }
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
    }

    // MARK: Authenticated protocol

    private func handleAuthenticated(_ envelope: Envelope, raw: Data, session: WSSession) async {
        guard let senderRoutingID = session.routingID else { return }
        let socket = session.socket
        switch envelope.type {
        case .hello:
            await sendError(socket, .alreadyAuthed, detail: "connection already authenticated")

        case .receipt, .typing:
            await sendError(socket, .unsupportedType, detail: "receipt/typing are direct-transport-only")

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
            // Stream ALL queued envelopes verbatim, then the "done" sentinel.
            // Envelopes remain queued until acked (PLAN §7).
            guard await limiter.allow(session.ip) else {
                await sendError(socket, .rate)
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

        case .msg, .chunk, .endpoints, .call:
            await route(envelope, raw: raw, senderRoutingID: senderRoutingID, socket: socket)
        }
    }

    /// Route one msg/chunk/endpoints/call envelope: verify signature, enforce
    /// limits, deliver live to a connected recipient or enqueue + fire the
    /// push hook (PLAN §7/§8). Call signaling (M6) rides the same opaque-
    /// ciphertext path — relays never learn it is a call, only its size.
    private func route(
        _ envelope: Envelope,
        raw: Data,
        senderRoutingID: String,
        socket: any ClientSocket
    ) async {
        // Abuse controls first (PLAN §12): per-IP token bucket, then signature
        // (every envelope is verified before routing), then the per-identity
        // daily message cap from the registration record.
        guard await limiter.allow(socket.peer) else {
            await sendError(socket, .rate)
            return
        }
        guard envelope.verifySignature() else {
            await sendError(socket, .badSignature, detail: "unsigned or invalid envelope dropped")
            return
        }
        guard await registrations.recordMessage(senderRoutingID, dailyLimit: config.dailyMessageLimit) else {
            await sendError(socket, .rate, detail: "daily message limit reached")
            return
        }
        guard let recipientBundle = envelope.to.flatMap(IdentityPublicBundle.init(base64:)),
              !Fingerprint.routingID(for: recipientBundle).isEmpty else {
            await sendError(socket, .badRecipient, detail: "recipient bundle malformed")
            return
        }
        let recipient = Fingerprint.routingID(for: recipientBundle)

        // Live delivery: send the frame verbatim to the recipient's socket.
        if let targetSessionID = byRoutingID[recipient], let target = sessions[targetSessionID] {
            logger.debug("routing envelope live", metadata: [
                "type": .string(envelope.type.rawValue),
                "from": .string(String(senderRoutingID.prefix(16))),
                "to": .string(String(recipient.prefix(16))),
            ])
            try? await target.socket.send(raw)
            return
        }

        // Offline: queue into the recipient inbox (quota-capped), then fire
        // the content-free push hook — only when queueing, never when live
        // delivering (PLAN §8). Calls wake the device with a VoIP push (M6).
        do {
            try await inbox.enqueue(
                routingID: recipient,
                envelope: envelope,
                maxInbox: config.maxInbox
            )
        } catch InboxError.quotaExceeded {
            await sendError(socket, .quota, detail: "recipient inbox full")
            return
        } catch {
            logger.error("inbox enqueue failed", metadata: ["error": "\(error)"])
            await sendError(socket, .badEnvelope, detail: "could not queue envelope")
            return
        }
        await push.notifyOffline(routingID: recipient, kind: envelope.type == .call ? .voip : .alert)
        logger.debug("envelope queued for offline recipient", metadata: [
            "type": .string(envelope.type.rawValue),
            "from": .string(String(senderRoutingID.prefix(16))),
            "to": .string(String(recipient.prefix(16))),
        ])
    }

    private func sendError(_ socket: any ClientSocket, _ code: RelayErrorFrame, detail: String = "") async {
        try? await socket.send(code.data(detail: detail))
    }
}
