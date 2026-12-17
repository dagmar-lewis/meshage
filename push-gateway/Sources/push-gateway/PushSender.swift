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

/// Which of the two content-free pushes to send (PLAN §8, M6).
/// Alert wakes a killed app to fetch queued mail; VoIP wakes it for an
/// incoming call (Apple requires PushKit VoIP + CallKit reporting — M6 D5).
enum PushKind: String, Sendable, CaseIterable {
    case alert
    case voip = "voip"

    /// Decode a wire-supplied kind string; unknown/absent = alert (v1 compat).
    static func parse(_ raw: String?) -> PushKind {
        PushKind(rawValue: raw?.lowercased() ?? "") ?? .alert
    }
}

/// Sends one content-free push. Implementations must throw
/// `PushDeliveryError.unregistered` when APNs says the token is dead.
protocol PushSender: Sendable {
    func send(routingID: String, token: String, kind: PushKind) async throws
}

/// Default sender when the APNS_* env vars are unset: logs and succeeds, so
/// the gateway runs (and the test suite passes) without Apple credentials.
struct LoggingPushSender: PushSender {
    let logger: Logger

    func send(routingID: String, token: String, kind: PushKind) async throws {
        logger.info(
            "push (logging-only; APNS_* not configured)",
            metadata: [
                "routingID": .string(routingID),
                "tokenPrefix": .string(String(token.prefix(8))),
                "kind": .string(kind.rawValue),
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

    func send(routingID: String, token: String, kind: PushKind) async throws {
        // The two payloads are different APNSMessage types, so the request is
        // built per kind — a ternary here defeats generic inference.
        switch kind {
        case .voip:
            let request = APNSRequest(
                message: PushPayloads.incomingCall(),
                deviceToken: token,
                pushType: .voip,
                expiration: .immediately,
                priority: .immediately,
                apnsID: nil,
                topic: topic,
                collapseID: nil
            )
            try await send(request, routingID: routingID)
        case .alert:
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
            try await send(request, routingID: routingID)
        }
    }

    private func send<Message: APNSMessage>(_ request: APNSRequest<Message>, routingID: String) async throws {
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

/// The only payloads this gateway ever sends (PLAN §8, M6 D5): both are
/// content-free — fixed copy, no user data. The alert wakes a killed app to
/// background-pull from its relay; the VoIP push carries only `sound`
/// (CallKit renders the incoming-call UI — alert text is forbidden there).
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

    /// Root-level `aps` payload for VoIP: sound only, no alert, no badge —
    /// everything user-visible comes from CallKit after the app fetches its
    /// relay inbox.
    struct IncomingCallAPS: APNSMessage {
        struct APS: Encodable, Sendable {
            let sound: APNSAlertNotificationSound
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

    /// Sound-only VoIP push (push type `voIP` is chosen by the sender).
    static func incomingCall() -> IncomingCallAPS {
        IncomingCallAPS(aps: .init(sound: .default))
    }
}
