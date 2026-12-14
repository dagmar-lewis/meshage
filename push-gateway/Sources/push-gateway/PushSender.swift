import APNS
import APNSCore
import Crypto
import Foundation
import Logging
import NIOCore

/// Delivery failure kinds the gateway cares about (PLAN §8).
enum PushDeliveryError: Error, Equatable {
    /// APNs reports the token is no longer valid (app uninstalled/reinstalled,
    /// token rotated) — the routes layer prunes it from the token store.
    case unregistered
    /// APNs rejected the push for another reason (bad topic, payload, ...).
    case rejected(String)
    /// Network/transport failure — token is kept, nothing to prune.
    case transport(String)
}

/// Sends one content-free "new message" push (PLAN §8). Implementations must
/// throw `PushDeliveryError.unregistered` when APNs says the token is dead.
protocol PushSender: Sendable {
    func send(routingID: String, token: String) async throws
}

/// Default sender when the APNS_* env vars are unset: logs and succeeds, so
/// the gateway runs (and the test suite passes) without Apple credentials.
struct LoggingPushSender: PushSender {
    let logger: Logger

    func send(routingID: String, token: String) async throws {
        logger.info(
            "push (logging-only; APNS_* not configured)",
            metadata: [
                "routingID": .string(routingID),
                "tokenPrefix": .string(String(token.prefix(8))),
            ]
        )
    }
}

/// Real APNs sender — JWT (.p8) auth over HTTP/2 via APNSwift (PLAN §8).
/// One client for the process lifetime (APNs token auth binds to a
/// connection; APNSwift manages re-signing internally).
final class APNsPushSender: PushSender, @unchecked Sendable {
    private let client: APNSClient<JSONDecoder, JSONEncoder>
    private let topic: String
    private let logger: Logger

    init(config: GatewayConfig, logger: Logger) throws {
        let keyPath = config.apnsKeyPath ?? ""
        let pem = try String(contentsOfFile: keyPath, encoding: .utf8)
        let configuration = APNSClientConfiguration(
            authenticationMethod: .jwt(
                privateKey: try P256.Signing.PrivateKey(pemRepresentation: pem),
                keyIdentifier: config.apnsKeyID ?? "",
                teamIdentifier: config.apnsTeamID ?? ""
            ),
            environment: config.apnsIsProduction ? .production : .development
        )
        self.client = APNSClient(
            configuration: configuration,
            eventLoopGroupProvider: .createNew,
            responseDecoder: JSONDecoder(),
            requestEncoder: JSONEncoder()
        )
        self.topic = config.apnsTopic
        self.logger = logger
    }

    func send(routingID: String, token: String) async throws {
        let request = APNSRequest(
            message: PushPayloads.newMessage(),
            deviceToken: token,
            pushType: .alert,
            expiration: .immediately,
            priority: .immediately,
            apnsID: nil,
            topic: topic,
            collapseID: nil
        )
        do {
            _ = try await client.send(request)
        } catch let error as APNSError {
            if error.reason == .unregistered {
                throw PushDeliveryError.unregistered
            }
            throw PushDeliveryError.rejected("\(error.reason?.reason ?? "unknown") (status \(error.responseStatus))")
        } catch {
            throw PushDeliveryError.transport("\(error)")
        }
    }
}

/// The single content-free payload this gateway ever sends (PLAN §8):
/// alert + `content-available: 1` so a killed app wakes and background-pulls
/// from its relay. It carries NO message content — the body is fixed copy,
/// not data.
enum PushPayloads {
    /// Root-level `aps` payload: alert (title/body) + sound + background flag.
    struct NewMessageAPS: APNSMessage {
        struct APS: Encodable, Sendable {
            enum CodingKeys: String, CodingKey {
                case alert
                case sound
                case contentAvailable = "content-available"
            }

            let alert: APNSAlertNotificationContent
            let sound: APNSAlertNotificationSound
            let contentAvailable: Int
        }

        enum CodingKeys: String, CodingKey {
            case aps
        }

        let aps: APS
    }

    /// Title "New message", body "Open to fetch", default sound,
    /// `content-available: 1`, and no custom data fields.
    static func newMessage() -> NewMessageAPS {
        NewMessageAPS(
            aps: .init(
                alert: .init(title: .raw("New message"), body: .raw("Open to fetch")),
                sound: .default,
                contentAvailable: 1
            )
        )
    }
}
