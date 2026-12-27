import AsyncHTTPClient
import Foundation
import Logging
import MeshCore
import NIOCore
import RelayCore

/// POSTs `{"routingID": ..., "relayURL": ..., "kind": ..., "preview": …,
/// "conv": …}` to `<gateway>/push`, and token registrations to
/// `<gateway>/register`, with `X-Shared-Secret` headers (PLAN §8 / PLAN-v5
/// §5.5). Failures are logged, never surfaced to the sender — the envelope is
/// already queued and safe.
struct RelayPushHook: PushNotifying {
    struct PushBody: Codable, Sendable {
        let routingID: String
        let relayURL: String
        let kind: String
        /// The sender's sealed notification preview (`Envelope.push`), opaque
        /// here and to the gateway — only the recipient's device opens it.
        let preview: String?
        /// Conversation id, so a notification tap can open the thread.
        let conv: String?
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
    let metrics: RelayMetrics?

    /// Build from config: a Noop hook when the gateway URL is unset.
    static func make(
        config: RelayConfig,
        client: HTTPClient = .shared,
        logger: Logger,
        metrics: RelayMetrics? = nil
    ) -> PushNotifying {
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
            logger: logger,
            metrics: metrics
        )
    }

    func notifyOffline(routingID: String, kind: PushNotifyKind, context: PushContext) async {
        Task { await post(routingID: routingID, kind: kind, context: context) }
    }

    func registerToken(routingID: String, token: RelayPushToken) async {
        Task { await postRegister(routingID: routingID, token: token) }
    }

    private func post(routingID: String, kind: PushNotifyKind, context: PushContext) async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let payload = try? encoder.encode(
            PushBody(routingID: routingID, relayURL: relayURL, kind: kind.rawValue, preview: context.preview, conv: context.conv)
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
        metrics?.increment(.pushHookRequests)
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let response = try await client.execute(request, timeout: .seconds(10))
            let elapsed = clock.now - started
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            metrics?.observe(.pushHookLatency, seconds: seconds)
            if !(200..<300).contains(response.status.code) {
                metrics?.increment(.pushHookFailures)
                logger.warning(
                    "push gateway rejected hook",
                    metadata: ["status": "\(response.status.code)", "routingID": .string(RoutingID.logPrefix(routingID))]
                )
            }
        } catch {
            metrics?.increment(.pushHookFailures)
            logger.warning(
                "push gateway hook failed",
                metadata: ["error": "\(error)", "routingID": .string(RoutingID.logPrefix(routingID))]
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
        metrics?.increment(.pushHookRequests)
        do {
            let response = try await client.execute(request, timeout: .seconds(10))
            if !(200..<300).contains(response.status.code) {
                metrics?.increment(.pushHookFailures)
                logger.warning(
                    "push gateway rejected token registration",
                    metadata: ["status": "\(response.status.code)", "kind": .string(token.kind)]
                )
            } else {
                logger.debug("push token registered", metadata: ["kind": .string(token.kind)])
            }
        } catch {
            metrics?.increment(.pushHookFailures)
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
