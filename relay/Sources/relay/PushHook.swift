import AsyncHTTPClient
import Foundation
import Logging
import MeshCore
import NIOCore

/// Which wake-up the gateway should send (M6): a new-message alert or a
/// PushKit VoIP push for an incoming call. Wire strings match the gateway's
/// `/push` body contract.
enum PushNotifyKind: String, Sendable {
    case alert
    case voip
}

/// Notifies the push gateway (PLAN §8) that an offline identity has queued
/// mail (or is being called, M6), and forwards app-registered push tokens to
/// the gateway's `/register` (PLAN-v5 §5.5 — the binding is authenticated on
/// the relay socket, so a client can only register tokens for itself).
protocol PushNotifying: Sendable {
    /// Fire-and-forget: implementations must never throw into the routing
    /// path and should return immediately (do the network work in a Task).
    func notifyOffline(routingID: String, kind: PushNotifyKind) async
    /// Bind a push token (kind "alert" or "voip") to an authenticated identity.
    func registerToken(routingID: String, token: RelayPushToken) async
}

extension PushNotifying {
    /// Queued user mail — the default hook (PLAN §8).
    func notifyOffline(routingID: String) async {
        await notifyOffline(routingID: routingID, kind: .alert)
    }
}

/// No-op hook used when `RELAY_PUSH_GATEWAY_URL` is unset.
struct NoopPushNotifier: PushNotifying {
    func notifyOffline(routingID: String, kind: PushNotifyKind) async {}
    func registerToken(routingID: String, token: RelayPushToken) async {}
}

/// POSTs `{"routingID": ..., "relayURL": ..., "kind": ...}` to
/// `<gateway>/push`, and token registrations to `<gateway>/register`, with
/// `X-Shared-Secret` headers (PLAN §8 / PLAN-v5 §5.5). Failures are logged,
/// never surfaced to the sender — the envelope is already queued and safe.
struct RelayPushHook: PushNotifying {
    struct PushBody: Codable, Sendable {
        let routingID: String
        let relayURL: String
        let kind: String
    }

    struct RegisterBody: Codable, Sendable {
        let routingID: String
        let token: String
        let kind: String
    }

    let gatewayPushURL: String
    /// Gateway token-registration URL (`<gateway>/register`).
    let gatewayRegisterURL: String
    /// Secret for the relay → gateway push hook (`RELAY_PUSH_SHARED_SECRET`).
    let sharedSecret: String?
    /// Secret the gateway requires on `/register` (`RELAY_PUSH_REGISTER_SECRET`,
    /// same value as the gateway's `GATEWAY_SHARED_SECRET`).
    let registerSecret: String?
    let relayURL: String
    let client: HTTPClient
    let logger: Logger

    /// Build from config: a Noop hook when the gateway URL is unset.
    static func make(config: RelayConfig, client: HTTPClient = .shared, logger: Logger) -> PushNotifying {
        guard let gateway = config.pushGatewayURL.nonEmpty else {
            return NoopPushNotifier()
        }
        let base = gateway.hasSuffix("/") ? String(gateway.dropLast()) : gateway
        return RelayPushHook(
            gatewayPushURL: base + "/push",
            gatewayRegisterURL: base + "/register",
            sharedSecret: config.pushSharedSecret,
            registerSecret: config.pushRegisterSecret,
            relayURL: config.effectivePublicURL,
            client: client,
            logger: logger
        )
    }

    func notifyOffline(routingID: String, kind: PushNotifyKind) async {
        Task { await post(routingID: routingID, kind: kind) }
    }

    func registerToken(routingID: String, token: RelayPushToken) async {
        Task { await postRegister(routingID: routingID, token: token) }
    }

    private func post(routingID: String, kind: PushNotifyKind) async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let payload = try? encoder.encode(
            PushBody(routingID: routingID, relayURL: relayURL, kind: kind.rawValue)
        ) else {
            return
        }
        var request = HTTPClientRequest(url: gatewayPushURL)
        request.method = .POST
        request.headers.add(name: "content-type", value: "application/json")
        if let sharedSecret {
            request.headers.add(name: "X-Shared-Secret", value: sharedSecret)
        }
        request.body = .bytes(ByteBuffer(bytes: [UInt8](payload)))
        do {
            let response = try await client.execute(request, timeout: .seconds(10))
            if !(200..<300).contains(response.status.code) {
                logger.warning(
                    "push gateway rejected hook",
                    metadata: ["status": "\(response.status.code)", "routingID": .string(routingID)]
                )
            }
        } catch {
            logger.warning(
                "push gateway hook failed",
                metadata: ["error": "\(error)", "routingID": .string(routingID)]
            )
        }
    }

    private func postRegister(routingID: String, token: RelayPushToken) async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let payload = try? encoder.encode(
            RegisterBody(routingID: routingID, token: token.token, kind: token.kind)
        ) else {
            return
        }
        var request = HTTPClientRequest(url: gatewayRegisterURL)
        request.method = .POST
        request.headers.add(name: "content-type", value: "application/json")
        if let registerSecret {
            request.headers.add(name: "X-Shared-Secret", value: registerSecret)
        }
        request.body = .bytes(ByteBuffer(bytes: [UInt8](payload)))
        do {
            let response = try await client.execute(request, timeout: .seconds(10))
            if !(200..<300).contains(response.status.code) {
                logger.warning(
                    "push gateway rejected token registration",
                    metadata: ["status": "\(response.status.code)", "kind": .string(token.kind)]
                )
            } else {
                logger.debug("push token registered", metadata: ["kind": .string(token.kind)])
            }
        } catch {
            logger.warning(
                "push token registration failed",
                metadata: ["error": "\(error)", "kind": .string(token.kind)]
            )
        }
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        flatMap { $0.isEmpty ? nil : $0 }
    }
}
