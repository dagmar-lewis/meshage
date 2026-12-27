import Foundation
import Logging
import MeshCore

/// One connected client, pre- or post-authentication.
public struct WSSession: Sendable {
    public let socket: any ClientSocket
    /// IP label for per-IP rate limiting.
    public let ip: String
    /// Challenge body sent at accept — the client's hello must echo it signed.
    public let challenge: Data
    /// Set after a valid signed hello: the sender's routing ID (64-char hex).
    public var routingID: String?
    /// Cancelled once the signed hello authenticates (PLAN §7 auth deadline);
    /// unauthenticated sockets used to sit in the session table forever.
    public var authDeadline: Task<Void, Never>?
    /// PoW difficulty this connection's challenge advertised (0 = none). The
    /// hello is verified against this, not the live config, so a runtime
    /// settings change cannot invalidate an in-flight handshake.
    public var powDifficulty: Int = 0
}

/// The relay's WebSocket brain (PLAN §7): challenge authentication, envelope
/// routing, inbox fetch/ack, quota and rate enforcement, live push.
///
/// Transport-agnostic: routes and tests drive it with `ClientSocket` handles.
/// The relay NEVER modifies routed envelopes and NEVER stores plaintext
/// (bodies are ciphertext — PLAN §5/§7).
///
/// Delivery contract (PLAN-v5 §4.2), store first:
/// ```
/// Sender                      Relay                               Recipient
///   │ msg{id,seq,sig,body}      │                                   │
///   ├──────────────────────────►│ verify signature · limits          │
///   │                           │ 1. COMMIT to the recipient inbox   │
///   │◄── relayReceived{id} ─────┤ 2. session live? push the frame ──►│ verify · decrypt · COMMIT to DB
///   │      (state → sent)       │ 3. otherwise: push notification    │
///   │                           │◄──────────────── relayAck[id] ─────┤  (only after the commit)
///   │                           │ DELETE the inbox row               │
/// ```
public actor WebSocketHub {
    private let inbox: InboxStore
    private let registrations: RegistrationStore
    private let blocklist: BlocklistStore
    /// Coarse per-IP backstop (all clients behind one proxy share it).
    private let limiter: RateLimiter
    /// Per-identity message bucket — the real post-auth limit, because many
    /// people can share one proxy IP (carrier NAT, Caddy, Funnel).
    private let identityLimiter: RateLimiter
    /// Per-identity fetch/ack bucket — catch-up drains must not starve behind
    /// the message bucket.
    private let fetchLimiter: RateLimiter
    /// Per-identity bucket for live-only typing/presence frames.
    private let ephemeralLimiter: RateLimiter
    private let push: PushNotifying
    private let config: RelayConfig
    private let logger: Logger
    private let metrics: RelayMetrics
    /// Signs the challenge when configured (see `RelayIdentity`). Mutable so
    /// an operator rotation can take effect without a restart.
    private var identity: (any IdentityKeystore)?
    /// Signed proof links allowing pinned clients to follow a rotation.
    private var rotationChain: [RelayRotationLink]
    private let pushPrefs: PushPrefsStore?
    private let reports: ReportStore?
    private let reportLimiter: RateLimiter
    private let quotas: QuotaStore?

    // Runtime operator settings (admin `/admin/drain`, `/admin/settings`).
    private var draining = false
    private var powDifficultyOverride: Int?
    private var inboxEvictionOverride: InboxEvictionPolicy?
    /// Adaptive load-shedding deadline (nil / past = healthy).
    private var shedUntil: ContinuousClock.Instant?

    private var sessions: [String: WSSession] = [:]
    private var byRoutingID: [String: String] = [:]
    /// Last push-gateway wake per recipient (push coalescing).
    private var lastPushAt: [String: Date] = [:]

    public init(
        inbox: InboxStore,
        registrations: RegistrationStore,
        blocklist: BlocklistStore,
        limiter: RateLimiter,
        push: PushNotifying,
        config: RelayConfig,
        logger: Logger,
        metrics: RelayMetrics = RelayMetrics(),
        identity: (any IdentityKeystore)? = nil,
        rotationChain: [RelayRotationLink] = [],
        pushPrefs: PushPrefsStore? = nil,
        reports: ReportStore? = nil,
        reportLimiter: RateLimiter? = nil,
        quotas: QuotaStore? = nil
    ) {
        self.inbox = inbox
        self.registrations = registrations
        self.blocklist = blocklist
        self.limiter = limiter
        self.identityLimiter = RateLimiter(
            capacity: config.identityMessageBurst,
            refillPerSecond: config.identityMessageRefillPerSecond
        )
        self.fetchLimiter = RateLimiter(perMinute: config.identityFetchPerMinute)
        self.ephemeralLimiter = RateLimiter(perMinute: config.ephemeralPerMinute)
        self.push = push
        self.config = config
        self.logger = logger
        self.metrics = metrics
        self.identity = identity
        self.rotationChain = rotationChain
        self.pushPrefs = pushPrefs
        self.reports = reports
        self.reportLimiter = reportLimiter ?? RateLimiter(
            capacity: max(1, config.reportsPerHour),
            refillPerSecond: Double(max(1, config.reportsPerHour)) / 3600.0
        )
        self.quotas = quotas
    }

    private var effectivePowDifficulty: Int { powDifficultyOverride ?? config.powDifficulty }
    private var effectiveInboxEviction: InboxEvictionPolicy { inboxEvictionOverride ?? config.inboxEviction }

    // MARK: Runtime settings / drain

    public func isDraining() -> Bool { draining }

    /// Enter or leave maintenance drain. Enabling closes every live session
    /// with a retry hint and makes `accept` refuse new sockets, so a relay can
    /// be upgraded/backed up without dropping stored mail. Returns closed count.
    @discardableResult
    public func setDraining(_ on: Bool) async -> Int {
        if on == draining { return 0 }
        draining = on
        guard on else { return 0 }
        let targets = sessions
        sessions.removeAll()
        byRoutingID.removeAll()
        for (_, session) in targets {
            session.authDeadline?.cancel()
            if let data = try? RelayErrorFrame.rate.frame(retryAfterMs: 5_000, detail: "relay is draining").encoded() {
                try? await session.socket.send(data)
            }
            await session.socket.close()
        }
        metrics.setGauge(.sessionsConnected, 0)
        logger.notice("relay entered drain mode", metadata: ["closedSessions": .string("\(targets.count)")])
        return targets.count
    }

    /// True while the relay is shedding non-essential load after slow DB
    /// commits (new connections + blob uploads refused; existing message
    /// routing continues).
    public func shouldShed() -> Bool {
        guard let shedUntil else { return false }
        return ContinuousClock.now < shedUntil
    }

    public func runtimeSnapshot() -> (draining: Bool, powDifficulty: Int, inboxEviction: InboxEvictionPolicy) {
        (draining, effectivePowDifficulty, effectiveInboxEviction)
    }

    public func setRuntimeSettings(powDifficulty: Int? = nil, inboxEviction: InboxEvictionPolicy? = nil) {
        if let powDifficulty { powDifficultyOverride = max(0, min(32, powDifficulty)) }
        if let inboxEviction { inboxEvictionOverride = inboxEviction }
    }

    /// Replace the signing identity after a deliberate key rotation.
    public func updateRelayIdentity(signer: any IdentityKeystore, rotationChain: [RelayRotationLink]) {
        identity = signer
        self.rotationChain = rotationChain
    }

    public func signingAvailable() -> Bool { identity != nil }

    // MARK: Lifecycle

    /// Register a fresh connection and send the signed-hello challenge:
    /// `Envelope(type: .hello, body: <32 random bytes as hex>)` (PLAN §7),
    /// signed by the relay identity when one is configured and carrying the
    /// proof-of-work difficulty it demands. Arms the auth deadline
    /// (`RELAY_AUTH_TIMEOUT_SECONDS`) so sockets that never complete the
    /// handshake are closed instead of leaking.
    public func accept(socket: any ClientSocket) async {
        if draining {
            metrics.reject(.draining)
            if let data = try? RelayErrorFrame.rate.frame(retryAfterMs: 5_000, detail: "relay is draining").encoded() {
                try? await socket.send(data)
            }
            await socket.close()
            return
        }
        if shouldShed() {
            metrics.reject(.loadShed)
            if let data = try? RelayErrorFrame.rate.frame(retryAfterMs: 2_000, detail: "relay is shedding load").encoded() {
                try? await socket.send(data)
            }
            await socket.close()
            return
        }
        let nonce = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let hex = Data(nonce).hexString
        let difficulty = effectivePowDifficulty
        let challenge: Envelope
        do {
            challenge = try RelayHandshake.challenge(
                nonce: Data(hex.utf8),
                powDifficulty: difficulty,
                signer: identity,
                rotationChain: rotationChain
            )
        } catch {
            logger.error("could not build the relay challenge", metadata: ["error": "\(error)"])
            await socket.close()
            return
        }
        sessions[socket.connectionID] = WSSession(
            socket: socket,
            ip: socket.peer,
            challenge: challenge.body ?? Data(),
            routingID: nil,
            authDeadline: nil,
            powDifficulty: difficulty
        )
        metrics.increment(.sessionsAccepted)
        metrics.setGauge(.sessionsConnected, Double(sessions.count))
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
        metrics.increment(.sessionsEvictedUnauthenticated)
        metrics.setGauge(.sessionsConnected, Double(sessions.count))
        logger.debug("closing socket past auth deadline", metadata: ["connectionID": .string(connectionID)])
        try? await session.socket.send(RelayErrorFrame.auth.frame(detail: "authentication deadline exceeded").encoded())
        await session.socket.close()
    }

    /// Drop a connection and its routing entry. When the identity has mail
    /// waiting that never reached the device — a write to a half-open socket
    /// "succeeded" locally, so no push fired at routing time — push now.
    public func disconnect(socket: any ClientSocket) async {
        guard let session = sessions.removeValue(forKey: socket.connectionID) else { return }
        session.authDeadline?.cancel()
        metrics.setGauge(.sessionsConnected, Double(sessions.count))
        guard let routingID = session.routingID else { return }
        if byRoutingID[routingID] == socket.connectionID {
            byRoutingID.removeValue(forKey: routingID)
        }
        // Another socket for the same identity may still be live ("last
        // connection wins; earlier sockets stay open") — leave delivery to it.
        guard byRoutingID[routingID] == nil else { return }
        let pending = await inbox.count(routingID: routingID)
        guard pending > 0 else { return }
        let kind = await inbox.pendingKind(routingID: routingID)
        logger.debug("session closed with pending mail — pushing", metadata: [
            "to": .string(RoutingID.logPrefix(routingID)),
            "pending": .string("\(pending)"),
        ])
        if kind == .alert, let pushPrefs, await pushPrefs.allowsAlert(recipient: routingID, conv: nil) == false {
            return
        }
        metrics.increment(.messagesPushed)
        await push.notifyOffline(routingID: routingID, kind: kind, context: .none)
    }

    /// Close every session authenticated as `routingID` (an operator ban
    /// takes effect on live connections too). Returns how many were closed.
    @discardableResult
    public func disconnect(routingID: String) async -> Int {
        let targets = sessions.filter { $0.value.routingID == routingID }
        for (connectionID, session) in targets {
            sessions.removeValue(forKey: connectionID)
            session.authDeadline?.cancel()
            try? await session.socket.send(RelayErrorFrame.auth.frame(detail: "banned").encoded())
            await session.socket.close()
        }
        byRoutingID.removeValue(forKey: routingID)
        metrics.setGauge(.sessionsConnected, Double(sessions.count))
        return targets.count
    }

    /// Handle one raw client frame (one JSON message per WebSocket frame).
    /// Application envelopes are tried first; MeshCore relay control frames
    /// (`relayAck`, `relayFetch`, `relayPing`, …) are second; anything else is
    /// a malformed frame.
    public func handleFrame(_ frame: Data, from socket: any ClientSocket) async {
        guard let session = sessions[socket.connectionID] else { return } // unknown/closed socket
        guard frame.count <= config.maxMessageBytes else {
            metrics.reject(.tooLarge)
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
        metrics.reject(.badEnvelope)
        await sendError(socket, .badEnvelope, detail: "frame is neither an envelope nor a relay control frame")
    }

    // MARK: Inspection (observability + tests)

    public func authedRoutingID(for socket: any ClientSocket) -> String? {
        sessions[socket.connectionID]?.routingID
    }

    public func connectedRoutingIDs() -> [String] {
        Array(byRoutingID.keys).sorted()
    }

    public func sessionCount() -> Int {
        sessions.count
    }

    /// True while `routingID` has a live session.
    public func isConnected(routingID: String) -> Bool {
        guard let id = byRoutingID[routingID] else { return false }
        return sessions[id] != nil
    }

    // MARK: HTTP fallback API helpers

    /// Process one authenticated HTTP fallback request's envelope through the
    /// exact same routing path as a WebSocket frame. The returned frames are
    /// what the hub would have sent back on that (detached) client socket.
    public func handleHTTPEnvelope(_ raw: Data, routingID: String, peer: String) async -> [Data] {
        guard raw.count <= config.maxMessageBytes else {
            return [(try? RelayErrorFrame.tooLarge.frame(detail: "frame exceeds RELAY_MAX_MESSAGE_BYTES").encoded())].compactMap { $0 }
        }
        guard let envelope = try? Envelope.decode(raw) else {
            return [(try? RelayErrorFrame.badEnvelope.frame(detail: "body is not an envelope").encoded())].compactMap { $0 }
        }
        let collector = CollectingClientSocket(peer: peer)
        let session = WSSession(
            socket: collector, ip: peer, challenge: Data(), routingID: routingID,
            authDeadline: nil, powDifficulty: 0
        )
        await handleAuthenticated(envelope, raw: raw, session: session)
        return await collector.collected()
    }

    /// Cursor-paginated inbox fetch for the HTTP fallback API (same fetch
    /// rate-limit bucket as WebSocket clients). Nil = rate limited.
    public func httpFetchPage(routingID: String, limit: Int, cursor: String?, at now: Date = Date()) async throws -> InboxPage? {
        guard await fetchLimiter.allow(routingID) else { return nil }
        return try await inbox.fetchPage(routingID: routingID, limit: limit, cursor: cursor, at: now)
    }

    /// Batch ack for the HTTP fallback API (records tombstones; same bucket
    /// accounting as a WebSocket relayAck).
    @discardableResult
    public func httpAck(routingID: String, ids: [String]) async -> Int {
        let removed = await inbox.ack(routingID: routingID, envelopeIDs: ids)
        metrics.addGauge(.inboxDepth, -Double(removed))
        metrics.increment(.envelopesAcked, Int64(removed))
        return removed
    }

    /// Sender-scoped status for the HTTP fallback API.
    public func httpStatus(routingID: String, ids: [String]) async -> [RelayStatusResult] {
        await inbox.status(ids: ids, sender: routingID)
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
            let removed = await inbox.ack(routingID: senderRoutingID, envelopeIDs: ids)
            metrics.addGauge(.inboxDepth, -Double(removed))
            metrics.increment(.envelopesAcked, Int64(removed))
            logger.debug("ack", metadata: [
                "routingID": .string(RoutingID.logPrefix(senderRoutingID)),
                "count": .string("\(ids.count)"),
            ])

        case .fetch(let request):
            guard await fetchLimiter.allow(senderRoutingID) else {
                metrics.reject(.rate)
                await sendError(socket, .rate, ref: nil, retryAfterMs: 5_000)
                return
            }
            let clock = ContinuousClock()
            let started = clock.now
            // Cursor-based: the page AFTER the cursor, never the un-acked head
            // again. `limit <= 0` streams everything (legacy callers).
            let page: InboxPage
            do {
                page = try await inbox.fetchPage(routingID: senderRoutingID, limit: request.limit, cursor: request.cursor)
            } catch {
                logger.error("fetch failed", metadata: ["error": "\(error)"])
                await sendError(socket, .badEnvelope, detail: "could not read the inbox")
                return
            }
            metrics.increment(.envelopesFetched, Int64(page.envelopes.count))
            metrics.observe(.fetchLatency, seconds: elapsed(since: started, clock: clock))
            if let ageMs = page.oldestAgeMs {
                metrics.observe(.queueAge, seconds: Double(ageMs) / 1000.0)
            }
            logger.debug("fetch request", metadata: [
                "routingID": .string(RoutingID.logPrefix(senderRoutingID)),
                "streamed": .string("\(page.envelopes.count)"),
                "remaining": .string("\(page.remaining)"),
            ])
            for envelope in page.envelopes {
                guard let data = try? envelope.encoded() else { continue }
                do {
                    try await socket.send(data)
                } catch {
                    logger.debug("fetch interrupted by failed write", metadata: ["error": "\(error)"])
                    return
                }
            }
            if let data = try? RelayFrame.fetched(remaining: page.remaining, cursor: page.nextCursor).encoded() {
                try? await socket.send(data)
            }

        case .pushToken(let token):
            // Binding is authenticated: a connection may only register tokens
            // for its own identity (previously anyone could register for any
            // routing ID at the gateway).
            metrics.increment(.pushTokensRegistered)
            await push.registerToken(routingID: senderRoutingID, token: token)

        case .ping:
            if let data = try? RelayFrame.pong.encoded() {
                try? await socket.send(data)
            }

        case .pong:
            break // liveness is enforced by the WebSocket-layer heartbeat

        case .block(let ids):
            let senders = Array(ids.prefix(config.maxBlockListEntries))
            let newlyBlocked = await blocklist.block(recipient: senderRoutingID, senders: senders)
            // Free the slots the blocked senders' queued mail was holding.
            let purged = await inbox.deleteFrom(recipient: senderRoutingID, senders: senders)
            metrics.addGauge(.inboxDepth, -Double(purged))
            metrics.increment(.messagesBlocked, Int64(newlyBlocked + purged))
            logger.info("recipient blocked senders", metadata: [
                "routingID": .string(RoutingID.logPrefix(senderRoutingID)),
                "blocked": .string("\(newlyBlocked)"),
                "purged": .string("\(purged)"),
            ])

        case .unblock(let ids):
            _ = await blocklist.unblock(recipient: senderRoutingID, senders: Array(ids.prefix(config.maxBlockListEntries)))

        case .ephemeral(let to, let data):
            await forwardEphemeral(to: to, data: data, session: session)

        case .status(let request):
            guard await fetchLimiter.allow(senderRoutingID) else {
                metrics.reject(.rate)
                await sendError(socket, .rate, retryAfterMs: 5_000)
                return
            }
            let results = await inbox.status(ids: request.ids, sender: senderRoutingID)
            if let data = try? RelayFrame.statusResult(results).encoded() {
                try? await socket.send(data)
            }

        case .batch(let envelopes):
            guard envelopes.count <= 100 else {
                metrics.reject(.tooLarge)
                await sendError(socket, .tooLarge, detail: "relayBatch carries more than 100 envelopes")
                return
            }
            for raw in envelopes {
                guard raw.count <= config.maxMessageBytes else {
                    metrics.reject(.tooLarge)
                    await sendError(socket, .tooLarge, detail: "batch item exceeds RELAY_MAX_MESSAGE_BYTES")
                    continue
                }
                guard let envelope = try? Envelope.decode(raw) else {
                    metrics.reject(.badEnvelope)
                    await sendError(socket, .badEnvelope, detail: "batch item is not an envelope")
                    continue
                }
                await handleAuthenticated(envelope, raw: raw, session: session)
            }

        case .allow(let ids):
            await blocklist.allow(recipient: senderRoutingID, senders: Array(ids.prefix(config.maxBlockListEntries)))
            metrics.increment(.allowlistUpdates)

        case .unallow(let ids):
            await blocklist.unallow(recipient: senderRoutingID, senders: Array(ids.prefix(config.maxBlockListEntries)))
            metrics.increment(.allowlistUpdates)

        case .pushPrefs(let prefs):
            await pushPrefs?.set(recipient: senderRoutingID, prefs: prefs)
            metrics.increment(.pushPrefsUpdates)

        case .report(let request):
            guard let reports else {
                await sendError(socket, .unsupportedType, detail: "reports are not configured on this relay")
                return
            }
            guard RoutingID.isValid(request.accused), request.accused != senderRoutingID else {
                metrics.reject(.badEnvelope)
                await sendError(socket, .badEnvelope, detail: "report needs a valid accused routing ID")
                return
            }
            guard await reportLimiter.allow(senderRoutingID) else {
                metrics.reject(.rate)
                await sendError(socket, .rate, retryAfterMs: 60_000)
                return
            }
            do {
                let record = try await reports.record(
                    reporter: senderRoutingID,
                    accused: request.accused,
                    messageIDs: request.messageIDs,
                    reason: request.reason
                )
                metrics.increment(.reportsRecorded)
                if let data = try? RelayFrame.reportAck(id: record.id).encoded() {
                    try? await socket.send(data)
                }
            } catch {
                logger.error("report could not be stored", metadata: ["error": "\(error)"])
                await sendError(socket, .badEnvelope, detail: "report could not be stored")
            }

        case .statusResult, .reportAck:
            // Server → client only.
            await sendError(socket, .unsupportedType, detail: "relay frame is server-to-client only")
        }
    }

    /// A live-only envelope (typing, presence): verified like any envelope,
    /// forwarded verbatim when the recipient is connected, and dropped
    /// otherwise. Never stored, never acked, never pushed.
    private func forwardEphemeral(to: String, data: Data, session: WSSession) async {
        let socket = session.socket
        guard let senderRoutingID = session.routingID else { return }
        guard data.count <= config.maxEphemeralBytes, data.count <= config.maxMessageBytes else {
            await sendError(socket, .tooLarge)
            return
        }
        let decoded = try? Envelope.decode(data)
        guard let inner = decoded, inner.type == .typing, inner.to == to,
              inner.senderBundle.map({ Fingerprint.routingID(for: $0) }) == senderRoutingID,
              inner.verifySignature(),
              let recipientBundle = IdentityPublicBundle(base64: to) else {
            metrics.reject(.badEnvelope)
            await sendError(socket, .badEnvelope, ref: decoded?.id, detail: "ephemeral frame is not a valid typing envelope")
            return
        }
        guard await ephemeralLimiter.allow(senderRoutingID) else {
            metrics.reject(.rate)
            await sendError(socket, .rate, retryAfterMs: 1_000)
            return
        }
        let recipient = Fingerprint.routingID(for: recipientBundle)
        if await blocklist.isBlocked(recipient: recipient, sender: senderRoutingID) {
            metrics.increment(.ephemeralDropped)
            return
        }
        if let targetID = byRoutingID[recipient], let target = sessions[targetID] {
            do {
                try await target.socket.send(data)
                metrics.increment(.ephemeralForwarded)
            } catch {
                metrics.increment(.ephemeralDropped)
            }
        } else {
            metrics.increment(.ephemeralDropped)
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
        let fail: (RelayErrorFrame, String) async -> Void = { code, detail in
            self.metrics.increment(.authFailures)
            self.metrics.reject(code == .pow ? .pow : (code == .auth && detail == "banned" ? .banned : .auth))
            await self.sendError(socket, code, detail: detail)
            self.sessions.removeValue(forKey: socket.connectionID)
            await socket.close()
        }
        guard envelope.type == .hello,
              let bundle = envelope.senderBundle,
              envelope.body == session.challenge,
              envelope.verifySignature(),
              !Fingerprint.routingID(for: bundle).isEmpty else {
            await fail(.auth, "")
            return
        }
        let routingID = Fingerprint.routingID(for: bundle)

        // Operator bans: the identity may not connect at all.
        if await blocklist.isBanned(routingID) {
            logger.info("banned identity refused", metadata: ["routingID": .string(RoutingID.logPrefix(routingID))])
            await fail(.auth, "banned")
            return
        }

        // Proof of work, when the operator asks for it (PLAN.md §7 abuse
        // controls): the solution is bound to this connection's challenge and
        // to the identity, so it is neither replayable nor precomputable.
        if session.powDifficulty > 0 {
            let solved = envelope.powNonce
                .flatMap { Data(base64Encoded: $0) }
                .map { ProofOfWork.verify(challenge: session.challenge, subject: RelayHandshake.powSubject(for: bundle), difficulty: session.powDifficulty, nonce: $0) } ?? false
            guard solved else {
                await fail(.pow, "this relay requires proof of work on connect")
                return
            }
        }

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
        metrics.increment(.sessionsAuthenticated)
        logger.debug("client authenticated", metadata: ["routingID": .string(RoutingID.logPrefix(routingID))])
        // Welcome the v5 client: heartbeat cadence, server time (call
        // staleness), features, and ICE servers with fresh TURN credentials —
        // the one-URL contract (PLAN-v5 §3). Old clients tolerate the
        // unknown frame and keep working.
        if let data = try? RelayFrame.welcome(buildWelcome()).encoded() {
            try? await socket.send(data)
        }
        // Then say whether mail is already waiting, so a client that does not
        // fetch on connect still learns to (PLAN-v5 §4.3).
        let pending = await inbox.count(routingID: routingID)
        if let data = try? RelayFrame.notify(pending: pending).encoded() {
            try? await socket.send(data)
        }
    }

    /// The post-auth welcome (PLAN-v5 §4.3).
    private func buildWelcome() -> RelayWelcome {
        var features: [String] = [
            "pagination", RelayFeature.cursor, RelayFeature.block, RelayFeature.ephemeral,
            RelayFeature.limits, RelayFeature.status, RelayFeature.batch, RelayFeature.allow,
            RelayFeature.prefs, RelayFeature.report, RelayFeature.cards,
        ]
        var iceServers: [RelayICEServer]?
        if config.pushGatewayURL?.isEmpty == false {
            features.append(RelayFeature.push)
            features.append(RelayFeature.preview)
        }
        if identity != nil {
            features.append(RelayFeature.identity)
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
                features.append(RelayFeature.turn)
                metrics.increment(.turnCredentialsMinted)
            }
            iceServers = servers
        }
        let limits = RelayLimits(
            maxMessageBytes: config.maxMessageBytes,
            maxBlobBytes: config.maxBlobBytes,
            maxInbox: config.maxInbox,
            maxInboxBytes: config.maxInboxBytes,
            maxPerSenderUnacked: config.maxPerSenderUnacked,
            ttlDays: config.ttlDays,
            callTTLSeconds: config.callTTLSeconds,
            blobDeleteAfterFetchSeconds: config.blobDeleteAfterFetchSeconds,
            powDifficulty: effectivePowDifficulty
        )
        return RelayWelcome(
            heartbeatIntervalMs: config.heartbeatIntervalSeconds * 1000,
            serverTimeMs: Int64(Date().timeIntervalSince1970 * 1000),
            features: features,
            iceServers: iceServers,
            limits: limits
        )
    }

    // MARK: Authenticated protocol

    private func handleAuthenticated(_ envelope: Envelope, raw: Data, session: WSSession) async {
        guard let senderRoutingID = session.routingID else { return }
        let socket = session.socket
        switch envelope.type {
        case .hello:
            await sendError(socket, .alreadyAuthed, detail: "connection already authenticated")

        case .receipt:
            // Routed receipts are sealed and opaque to the relay since PLAN-v5
            // §6.3; offline recipients get them queued like any envelope.
            await route(envelope, raw: raw, senderRoutingID: senderRoutingID, socket: socket)

        case .typing:
            // As a stored envelope, typing is meaningless (a queued typing
            // indicator can only be stale). Live-only typing travels in a
            // `relayEphemeral` frame, which is never stored.
            await sendError(socket, .unsupportedType, detail: "typing must be sent as a relayEphemeral frame")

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
                metrics.reject(.rate)
                await sendError(socket, .rate, retryAfterMs: 5_000)
                return
            }
            let queued = await inbox.fetchAll(routingID: senderRoutingID)
            metrics.increment(.envelopesFetched, Int64(queued.count))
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

        case .unknown:
            // A type this relay does not know. Storing it would only make the
            // recipient re-fail on it; tell the sender plainly.
            metrics.reject(.unsupportedType)
            await sendError(socket, .unsupportedType, ref: envelope.id, detail: "this relay does not route envelope type \(envelope.type.rawValue)")
        }
    }

    /// Route one msg/chunk/endpoints/call/receipt envelope: verify signature,
    /// enforce limits, STORE FIRST, confirm durability to the sender, deliver
    /// live to a connected recipient, and coalesce a push when nothing was
    /// delivered live (PLAN-v5 §4.2). Call signaling (M6) rides the same
    /// opaque-ciphertext path — the relay stores and forwards it like mail.
    private func route(
        _ envelope: Envelope,
        raw: Data,
        senderRoutingID: String,
        socket: any ClientSocket
    ) async {
        let envelopeID = envelope.id
        let clock = ContinuousClock()
        let started = clock.now
        // Abuse controls (PLAN §12): per-identity bucket first (clients behind
        // one proxy share an IP, so IP buckets only backstop), coarse per-IP
        // limiter, then signature, then the per-identity daily cap.
        guard await identityLimiter.allow(senderRoutingID) else {
            metrics.reject(.identityRate)
            await sendError(socket, .rate, ref: envelopeID, retryAfterMs: 2_000, detail: "identity message bucket empty")
            return
        }
        guard await limiter.allow(socket.peer) else {
            metrics.reject(.rate)
            await sendError(socket, .rate, ref: envelopeID, retryAfterMs: 5_000, detail: "per-IP backstop")
            return
        }
        guard let envelopeSender = envelope.senderBundle,
              Fingerprint.routingID(for: envelopeSender) == senderRoutingID else {
            metrics.reject(.badSignature)
            await sendError(socket, .badSignature, ref: envelopeID, detail: "envelope sender does not match the authenticated identity")
            return
        }
        guard envelope.verifySignature() else {
            metrics.reject(.badSignature)
            await sendError(socket, .badSignature, ref: envelopeID, detail: "unsigned or invalid envelope dropped")
            return
        }
        let senderQuota = await quotas?.override(for: senderRoutingID)
        guard await registrations.recordMessage(senderRoutingID, dailyLimit: senderQuota?.dailyMessageLimit ?? config.dailyMessageLimit) else {
            metrics.reject(.dailyLimit)
            await sendError(socket, .rate, ref: envelopeID, detail: "daily message limit reached")
            return
        }
        guard let recipientBundle = envelope.to.flatMap(IdentityPublicBundle.init(base64:)),
              !Fingerprint.routingID(for: recipientBundle).isEmpty else {
            metrics.reject(.badRecipient)
            await sendError(socket, .badRecipient, ref: envelopeID, detail: "recipient bundle malformed")
            return
        }
        let recipient = Fingerprint.routingID(for: recipientBundle)

        // Recipient-controlled blocklist: accept silently. The sender sees the
        // same durable confirmation as everyone else, so it can neither learn
        // it is blocked nor fill the inbox with mail the app would discard.
        if await blocklist.isBlocked(recipient: recipient, sender: senderRoutingID) {
            metrics.increment(.messagesBlocked)
            logger.debug("dropping envelope from a blocked sender", metadata: [
                "from": .string(RoutingID.logPrefix(senderRoutingID)),
                "to": .string(RoutingID.logPrefix(recipient)),
            ])
            if let frame = try? RelayFrame.received(id: envelopeID).encoded() {
                try? await socket.send(frame)
            }
            return
        }

        // Operator shadow ban: same accept-and-drop contract, invisible to
        // the sender (socket stays open; every envelope is confirmed).
        if await blocklist.isShadowBanned(senderRoutingID) {
            metrics.increment(.shadowDropped)
            if let frame = try? RelayFrame.received(id: envelopeID).encoded() {
                try? await socket.send(frame)
            }
            return
        }

        // Unknown-sender gate (optional per-relay policy): when the recipient
        // synced an allowlist and this sender is not on it, the envelope goes
        // to the smaller, shorter-lived request bucket instead of the main inbox.
        let quarantined = await blocklist.shouldQuarantine(
            recipient: recipient,
            sender: senderRoutingID,
            policy: config.unknownSenderPolicy
        )
        let ttl: TimeInterval
        if envelope.type == .call {
            ttl = TimeInterval(config.callTTLSeconds)
        } else {
            let baseTTL = TimeInterval(config.ttlDays) * 86_400
            ttl = quarantined ? min(baseTTL, TimeInterval(config.requestTTLHours) * 3_600) : baseTTL
        }
        let recipientQuota = await quotas?.override(for: recipient)
        let maxInbox = recipientQuota?.maxInbox ?? (quarantined ? config.requestMaxInbox : config.maxInbox)
        let maxInboxBytes = recipientQuota?.maxInboxBytes ?? (quarantined ? config.requestMaxInboxBytes : config.maxInboxBytes)
        let maxPerSender = recipientQuota?.maxPerSenderUnacked ?? (quarantined ? config.requestMaxPerSender : config.maxPerSenderUnacked)

        // 1. STORE FIRST. A dead recipient socket can no longer lose the
        //    envelope — it stays queued until the recipient acks it after
        //    persisting (envelope-id idempotent, so sender retries are safe).
        //    Call envelopes expire quickly: a late one is only ever a stale ring.
        let outcome: InboxEnqueueOutcome
        let commitStarted = clock.now
        do {
            outcome = try await inbox.enqueueDetailed(
                routingID: recipient,
                envelope: envelope,
                maxInbox: maxInbox,
                ttl: ttl,
                eviction: effectiveInboxEviction,
                maxInboxBytes: maxInboxBytes,
                maxPerSender: maxPerSender,
                quarantined: quarantined
            )
        } catch InboxError.quotaExceeded {
            metrics.reject(quarantined ? .requestQuota : .quota)
            await sendError(socket, .quota, ref: envelopeID, retryAfterMs: 60_000, detail: "recipient inbox full")
            return
        } catch InboxError.byteQuotaExceeded {
            metrics.reject(quarantined ? .requestQuota : .inboxBytes)
            await sendError(socket, .quota, ref: envelopeID, retryAfterMs: 60_000, detail: "recipient inbox byte quota reached")
            return
        } catch InboxError.perSenderQuotaExceeded {
            metrics.reject(quarantined ? .requestQuota : .senderQuota)
            await sendError(socket, .quota, ref: envelopeID, retryAfterMs: 60_000, detail: "too many unacked envelopes from this sender")
            return
        } catch InboxError.storageFull {
            metrics.reject(.storageFull)
            await sendError(socket, .quota, ref: envelopeID, retryAfterMs: 120_000, detail: "relay storage is full")
            return
        } catch {
            logger.error("inbox enqueue failed", metadata: ["error": "\(error)"])
            metrics.reject(.storageFull)
            await sendError(socket, .badEnvelope, ref: envelopeID, detail: "could not queue envelope")
            return
        }
        let inserted = outcome.inserted
        if outcome.evicted > 0 {
            metrics.addGauge(.inboxDepth, -Double(outcome.evicted))
            metrics.increment(.envelopesEvicted, Int64(outcome.evicted))
        }
        if outcome.expired > 0 { metrics.increment(.envelopesExpired, Int64(outcome.expired)) }
        if inserted {
            metrics.addGauge(.inboxDepth, 1)
            if quarantined { metrics.increment(.messagesQuarantined) }
        }
        metrics.increment(.messagesRouted)
        metrics.observe(.inboxCommitLatency, seconds: elapsed(since: commitStarted, clock: clock))

        // 2. Confirm durability to the sender — this, not the socket write,
        //    is what flips the client's bubble to "sent" (PLAN-v5 §4.1).
        if let frame = try? RelayFrame.received(id: envelopeID).encoded() {
            try? await socket.send(frame)
        }

        // 3. Live push to every open session of the recipient (multi-socket
        //    / multi-device fan-out). On a failed write the envelope is
        //    already stored; the recipient drains it on reconnect, and the
        //    push hook fires when nothing was delivered live.
        var deliveredLive = false
        for target in sessions.values where target.routingID == recipient {
            logger.debug("routing envelope live", metadata: [
                "type": .string(envelope.type.rawValue),
                "from": .string(RoutingID.logPrefix(senderRoutingID)),
                "to": .string(RoutingID.logPrefix(recipient)),
            ])
            do {
                try await target.socket.send(raw)
                deliveredLive = true
                metrics.increment(.messagesDeliveredLive)
            } catch {
                logger.debug("live write failed; envelope remains queued", metadata: [
                    "error": "\(error)",
                    "to": .string(RoutingID.logPrefix(recipient)),
                ])
            }
        }

        // 4. Coalesced push: at most one wake per window per recipient, and
        //    only when nothing reached the device live (PLAN-v5 §5.5). The
        //    sender's sealed preview and the conversation id ride along.
        if !deliveredLive {
            await maybePush(
                recipient,
                kind: envelope.type == .call ? .voip : .alert,
                context: PushContext(preview: envelope.push, conv: envelope.conv),
                force: inserted
            )
        } else if envelope.type == .call {
            // Live write + no ack yet: the phone may be suspended with a
            // half-open socket (the write "succeeds" into buffers nobody
            // reads). If it has not pulled the call within a few seconds,
            // ring it via a VoIP push too.
            scheduleCallPushFallback(
                recipient: recipient,
                envelopeID: envelopeID,
                context: PushContext(preview: envelope.push, conv: envelope.conv)
            )
        }
        let routeSeconds = elapsed(since: started, clock: clock)
        metrics.observe(.routeLatency, seconds: routeSeconds)
        if config.loadShedThresholdMilliseconds > 0,
           routeSeconds * 1000 > config.loadShedThresholdMilliseconds,
           config.loadShedCooldownSeconds > 0 {
            shedUntil = ContinuousClock.now + .seconds(config.loadShedCooldownSeconds)
            metrics.increment(.loadShedActivations)
            logger.notice("route slow — shedding blobs/new connections", metadata: ["routeMs": .string("\(Int(routeSeconds * 1000))")])
        }
    }

    /// Arm the delayed VoIP-push fallback for a live-delivered call. The
    /// recipient's ack (after it persists the call) is what disarms it.
    private func scheduleCallPushFallback(recipient: String, envelopeID: String, context: PushContext) {
        // No gateway configured = the push notifier is a no-op anyway; the
        // short-lived task costs nothing and keeps the logic uniform.
        guard config.callPushFallbackSeconds > 0 else { return }
        let delay = config.callPushFallbackSeconds
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            await self.callPushFallback(recipient: recipient, envelopeID: envelopeID, context: context)
        }
    }

    private func callPushFallback(recipient: String, envelopeID: String, context: PushContext) async {
        // Acked in time → the device woke up and has the call.
        guard await inbox.contains(routingID: recipient, envelopeID: envelopeID) else { return }
        // A push already went out inside the coalescing window (e.g. the
        // socket was evicted in the meantime).
        let now = Date()
        if let last = lastPushAt[recipient], now.timeIntervalSince(last) < Double(config.pushCoalesceSeconds) { return }
        lastPushAt[recipient] = now
        metrics.increment(.messagesPushed)
        logger.debug("unacked call after live delivery — falling back to a VoIP push", metadata: [
            "to": .string(RoutingID.logPrefix(recipient)),
        ])
        await push.notifyOffline(routingID: recipient, kind: .voip, context: context)
    }

    /// Fire a (coalesced) push for `recipient` unless one went out within the
    /// window and the recipient already had mail waiting.
    private func maybePush(_ recipient: String, kind: PushNotifyKind, context: PushContext, force: Bool) async {
        let now = Date()
        let lastPush = lastPushAt[recipient]
        let depth = await inbox.count(routingID: recipient)
        let isFirstMail = depth <= 1
        let windowElapsed = lastPush.map { now.timeIntervalSince($0) >= Double(config.pushCoalesceSeconds) } ?? true
        guard force, isFirstMail || windowElapsed else { return }
        if kind == .alert, let pushPrefs, await pushPrefs.allowsAlert(recipient: recipient, conv: context.conv) == false {
            return
        }
        lastPushAt[recipient] = now
        metrics.increment(.messagesPushed)
        await push.notifyOffline(routingID: recipient, kind: kind, context: context)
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

    private func elapsed(since start: ContinuousClock.Instant, clock: ContinuousClock) -> Double {
        let components = (clock.now - start).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}


/// Detached socket that records hub output frames (used by `handleHTTPEnvelope`).
actor CollectingClientSocket: ClientSocket {
    nonisolated let connectionID = "http-\(UUID().uuidString)"
    nonisolated let peer: String
    private var frames: [Data] = []

    init(peer: String) {
        self.peer = peer
    }

    func send(_ data: Data) async throws {
        frames.append(data)
    }

    func close() async {}

    func collected() -> [Data] { frames }
}
