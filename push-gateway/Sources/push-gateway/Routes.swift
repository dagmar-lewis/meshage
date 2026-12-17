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

    init(config: GatewayConfig, logger: Logger, tokens: TokenStore? = nil, sender: PushSender? = nil) {
        let tokens = tokens ?? TokenStore(dataDir: URL(fileURLWithPath: config.dataDir))
        let sender = sender ?? PushSenderFactory.make(config: config, logger: logger)
        self.config = config
        self.logger = logger
        self.tokens = tokens
        self.sender = sender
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
        let tokens = await services.tokens.tokens(for: body.routingID, kind: kind)
        var sent = 0
        for token in tokens {
            do {
                try await services.sender.send(routingID: body.routingID, token: token, kind: kind)
                sent += 1
            } catch PushDeliveryError.unregistered {
                // Token is dead — prune it (PLAN §8).
                services.logger.info(
                    "pruning unregistered token",
                    metadata: ["routingID": .string(body.routingID), "kind": .string(kind.rawValue)]
                )
                try? await services.tokens.remove(routingID: body.routingID, token: token, kind: kind)
            } catch {
                services.logger.warning(
                    "push send failed",
                    metadata: ["error": "\(error)", "routingID": .string(body.routingID)]
                )
            }
        }
        return PushResultResponse(sent: sent)
    }
}

// MARK: Validation + shared secret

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

private func checkSharedSecret(_ req: Request, _ services: GatewayServices) throws {
    guard let secret = services.config.sharedSecret else { return }
    guard req.headers.first(name: "X-Shared-Secret") == secret else {
        throw Abort(.unauthorized, reason: "missing or invalid X-Shared-Secret header")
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
}

struct PushResultResponse: Content {
    let sent: Int
}
