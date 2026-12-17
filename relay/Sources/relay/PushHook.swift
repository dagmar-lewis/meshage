import AsyncHTTPClient
import Foundation
import Logging
import NIOCore

/// Which wake-up the gateway should send (M6): a new-message alert or a
/// PushKit VoIP push for an incoming call. Wire strings match the gateway's
/// `/push` body contract.
enum PushNotifyKind: String, Sendable {
    case alert
    case voip
}

/// Notifies the push gateway (PLAN §8) that an offline identity has queued
/// mail (or is being called, M6), so the gateway can wake the device with a
/// content-free APNs push.
protocol PushNotifying: Sendable {
    /// Fire-and-forget: implementations must never throw into the routing
    /// path and should return immediately (do the network work in a Task).
    func notifyOffline(routingID: String, kind: PushNotifyKind) async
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
}

/// POSTs `{"routingID": ..., "relayURL": ..., "kind": ...}` to
/// `<gateway>/push`, with an optional `X-Shared-Secret` header (PLAN §8).
/// Failures are logged, never surfaced to the sender — the envelope is
/// already queued and safe.
struct RelayPushHook: PushNotifying {
    struct PushBody: Codable, Sendable {
        let routingID: String
        let relayURL: String
        let kind: String
    }

    let gatewayPushURL: String
    let relayURL: String
    let sharedSecret: String?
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
            relayURL: config.effectivePublicURL,
            sharedSecret: config.pushSharedSecret,
            client: client,
            logger: logger
        )
    }

    func notifyOffline(routingID: String, kind: PushNotifyKind) async {
        Task { await post(routingID: routingID, kind: kind) }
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
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        flatMap { $0.isEmpty ? nil : $0 }
    }
}
