import MeshCore
import Logging
import Vapor

/// Service container shared by routes. Tests inject doubles through the
/// optional parameters.
struct GatewayServices: Sendable {
    let config: GatewayConfig
    let logger: Logger
    let tokens: TokenStore
    let sender: PushSender
    /// Per-IP token buckets for the two POST endpoints (best-effort: reset
    /// on restart).
    let pushLimiter: RateLimiter
    let registerLimiter: RateLimiter

    init(config: GatewayConfig, logger: Logger, tokens: TokenStore? = nil, sender: PushSender? = nil) {
        let tokens = tokens ?? TokenStore(dataDir: URL(fileURLWithPath: config.dataDir))
        let sender = sender ?? PushSenderFactory.make(config: config, logger: logger)
        self.config = config
        self.logger = logger
        self.tokens = tokens
        self.sender = sender
        self.pushLimiter = RateLimiter(perMinute: config.pushRateLimitPerMin)
        self.registerLimiter = RateLimiter(perMinute: config.registerRateLimitPerMin)
    }
}

/// Picks the real APNs sender when credentials are configured, else the
/// logging-only sender (PLAN §8: the gateway must run without credentials,
/// e.g. for self-hosters who skipped push).
enum PushSenderFactory {
    static func make(config: GatewayConfig, logger: Logger) -> PushSender {
        guard config.apnsConfigured else {
            return LoggingPushSender(logger: logger)
        }
        do {
            return try APNsPushSender(config: config, logger: logger)
        } catch {
            logger.error(
                "failed to load APNs credentials, falling back to logging-only sender",
                metadata: ["error": "\(error)"]
            )
            return LoggingPushSender(logger: logger)
        }
    }
}

/// HTTP surface (PLAN §8): health, device-token registration, relay push hook.
func routes(_ app: Application, services: GatewayServices) throws {
    // MARK: Health

    app.get("health") { _ in
        GatewayHealthResponse(ok: true, version: 1)
    }

    // MARK: Token registration (app → gateway)

    app.post("register") { req async throws -> RegisterAckResponse in
        try await checkRateLimit(req, services.registerLimiter, label: "register")
        try checkSharedSecret(req, services)
        let body: PushRegisterRequest
        do {
            body = try req.content.decode(PushRegisterRequest.self)
        } catch {
            throw Abort(.badRequest, reason: "malformed register payload")
        }
        guard isValidRoutingID(body.routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64-char hex")
        }
        guard isValidDeviceToken(body.token) else {
            throw Abort(.badRequest, reason: "token must be a non-empty hex string")
        }
        do {
            try await services.tokens.upsert(routingID: body.routingID, token: body.token, kind: PushKind.parse(body.kind))
            return RegisterAckResponse(ok: true)
        } catch {
            throw Abort(.internalServerError, reason: "token registry write failed")
        }
    }

    // MARK: Push hook (relay → gateway, PLAN §8)

    app.post("push") { req async throws -> PushResultResponse in
        try await checkRateLimit(req, services.pushLimiter, label: "push")
        try checkSharedSecret(req, services)
        let body: PushHookRequest
        do {
            body = try req.content.decode(PushHookRequest.self)
        } catch {
            throw Abort(.badRequest, reason: "malformed push payload")
        }
        guard isValidRoutingID(body.routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64-char hex")
        }
        let kind = PushKind.parse(body.kind)
        // The preview is sealed (decision D2) and only the recipient's
        // Notification Service Extension can open it: treat it as opaque —
        // never logged — and drop oversize ones so the APNs payload stays
        // well under the 4 KB alert limit. A dropped preview just degrades
        // the alert to the "New message" fallback; the wake-and-pull still
        // happens either way.
        var preview = body.preview
        if let supplied = preview, supplied.utf8.count > PushPayloads.maxPreviewBytes {
            services.logger.warning(
                "dropping oversize preview",
                metadata: ["bytes": "\(supplied.utf8.count)", "routingID": .string(logPrefix(body.routingID))]
            )
            preview = nil
        }
        var conv = body.conv
        if let supplied = conv, supplied.utf8.count > PushPayloads.maxConvBytes {
            services.logger.warning(
                "dropping oversize conv",
                metadata: ["bytes": "\(supplied.utf8.count)", "routingID": .string(logPrefix(body.routingID))]
            )
            conv = nil
        }
        // VoIP rings carry no preview — CallKit renders everything after the
        // app decrypts its sealed call header (M6 D5).
        if kind == .voip {
            preview = nil
        }
        let tokens = await services.tokens.tokens(for: body.routingID, kind: kind)
        var sent = 0
        for token in tokens {
            do {
                try await services.sender.send(routingID: body.routingID, token: token, kind: kind, preview: preview, conv: conv)
                sent += 1
            } catch PushDeliveryError.unregistered {
                // Token is dead (410 Unregistered / 400 BadDeviceToken) —
                // prune it (PLAN §8).
                services.logger.info(
                    "pruning invalid token",
                    metadata: ["routingID": .string(logPrefix(body.routingID)), "kind": .string(kind.rawValue)]
                )
                try? await services.tokens.remove(routingID: body.routingID, token: token, kind: kind)
            } catch {
                services.logger.warning(
                    "push send failed",
                    metadata: ["error": "\(error)", "routingID": .string(logPrefix(body.routingID))]
                )
            }
        }
        return PushResultResponse(sent: sent)
    }
}

// MARK: Validation + shared secret + rate limits

/// Routing IDs are 64-char lowercase hex (`Fingerprint.routingID` format).
func isValidRoutingID(_ routingID: String) -> Bool {
    guard routingID.count == 64 else { return false }
    return Data(hexString: routingID) != nil
}

/// APNs device tokens are hex; accept the practical length range.
func isValidDeviceToken(_ token: String) -> Bool {
    guard (8...256).contains(token.count) else { return false }
    return Data(hexString: token) != nil
}

/// Short prefix safe for logs — never log a full routing ID or device token,
/// and never a preview at all (PLAN-v5 §5.9).
func logPrefix(_ id: String) -> String {
    String(id.prefix(16))
}

/// Constant-time equality over UTF-8 bytes (XOR-fold): the compare time does
/// not depend on where the strings differ, so timing cannot probe the
/// secret. Header lengths are public, so unequal lengths return early.
func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let aBytes = Array(a.utf8)
    let bBytes = Array(b.utf8)
    guard aBytes.count == bBytes.count else { return false }
    var diff: UInt8 = 0
    for index in 0..<aBytes.count {
        diff |= aBytes[index] ^ bBytes[index]
    }
    return diff == 0
}

private func checkSharedSecret(_ req: Request, _ services: GatewayServices) throws {
    // Unset secret = open endpoint — the default compose keeps the gateway
    // on an internal network (a clear warning is logged at startup).
    guard let secret = services.config.sharedSecret else { return }
    guard constantTimeEquals(req.headers.first(name: "X-Shared-Secret") ?? "", secret) else {
        throw Abort(.unauthorized, reason: "missing or invalid X-Shared-Secret header")
    }
}

/// Per-IP token buckets (PLAN-v5 §5.5 hardening): 429 when the caller's
/// minute budget is spent. Requests the test transport sends have no peer
/// address — they share one "unknown" bucket.
private func checkRateLimit(_ req: Request, _ limiter: RateLimiter, label: String) async throws {
    let ip = req.peerAddress?.ipAddress ?? "unknown"
    guard await limiter.allow(ip) else {
        throw Abort(.tooManyRequests, reason: "rate limit exceeded for \(label)")
    }
}

// MARK: Request / response bodies

struct GatewayHealthResponse: Content {
    let ok: Bool
    let version: Int
}

struct PushRegisterRequest: Codable {
    let routingID: String
    let token: String
    /// `"alert"` (default) or `"voip"` (PushKit token, M6).
    let kind: String?
}

struct RegisterAckResponse: Content {
    let ok: Bool
}

struct PushHookRequest: Codable {
    let routingID: String
    let relayURL: String?
    /// `"alert"` (default) or `"voip"` (incoming call, M6).
    let kind: String?
    /// The sender's sealed notification preview (decision D2) — opaque
    /// base64 the gateway never opens or logs. Alert pushes only.
    let preview: String?
    /// Conversation id, so a notification tap can open the thread.
    let conv: String?
}

struct PushResultResponse: Content {
    let sent: Int
}
