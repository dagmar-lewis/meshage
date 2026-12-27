import APNS
import APNSCore
import Crypto
import Foundation
import Logging
import NIOCore

/// Delivery failure kinds the gateway cares about (PLAN §8).
enum PushDeliveryError: Error, Equatable {
    /// APNs reports the token is no longer valid (app uninstalled/reinstalled,
    /// token rotated, or `400 BadDeviceToken` — e.g. after a sandbox/
    /// production environment switch) — the routes layer prunes it from the
    /// token store.
    case unregistered
    /// APNs rejected the push for another reason (bad topic, payload, ...).
    case rejected(String)
    /// Network/transport failure — token is kept, nothing to prune.
    case transport(String)

    /// Map an APNs rejection to a delivery failure: dead tokens (`410
    /// Unregistered` and `400 BadDeviceToken`) prune; `DeviceTokenNotForTopic`
    /// usually means a gateway misconfiguration (wrong `APNS_TOPIC` or
    /// sandbox/production split), not a dead token — log it, keep the token.
    static func fromAPNsError(_ error: APNSError) -> PushDeliveryError {
        if error.reason == .unregistered || error.reason == .badDeviceToken {
            return .unregistered
        }
        return .rejected("\(error.reason?.reason ?? "unknown") (status \(error.responseStatus))")
    }
}

/// Which of the two pushes to send (PLAN §8, M6). Alert wakes a killed app
/// to fetch queued mail (optionally carrying the sender's sealed preview,
/// decision D2); VoIP wakes it for an incoming call (Apple requires PushKit
/// VoIP + CallKit reporting — M6 D5).
enum PushKind: String, Sendable, CaseIterable {
    case alert
    case voip = "voip"

    /// Decode a wire-supplied kind string; unknown/absent = alert (v1 compat).
    static func parse(_ raw: String?) -> PushKind {
        PushKind(rawValue: raw?.lowercased() ?? "") ?? .alert
    }
}

/// Sends one push. Implementations must throw
/// `PushDeliveryError.unregistered` when APNs says the token is dead.
protocol PushSender: Sendable {
    func send(routingID: String, token: String, kind: PushKind, preview: String?, conv: String?) async throws
}

/// Default sender when the APNS_* env vars are unset: logs and succeeds, so
/// the gateway runs (and the test suite passes) without Apple credentials.
struct LoggingPushSender: PushSender {
    let logger: Logger

    func send(routingID: String, token: String, kind: PushKind, preview: String?, conv: String?) async throws {
        // Log prefixes only — never the full routing ID, and never the
        // (sealed) preview at all.
        logger.info(
            "push (logging-only; APNS_* not configured)",
            metadata: [
                "routingID": .string(logPrefix(routingID)),
                "tokenPrefix": .string(String(token.prefix(8))),
                "kind": .string(kind.rawValue),
                "hasPreview": .string(String(preview != nil)),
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

    func send(routingID: String, token: String, kind: PushKind, preview: String?, conv: String?) async throws {
        // The three payload shapes are different APNSMessage types, so the
        // request is built per shape — a ternary here defeats generic
        // inference.
        switch kind {
        case .voip:
            // VoIP rings carry no preview — everything user-visible comes
            // from CallKit after the app decrypts its call header.
            try await send(
                PushRequests.incomingCall(token: token, topic: topic, conv: conv),
                routingID: routingID
            )
        case .alert:
            if let preview {
                try await send(
                    PushRequests.sealedPreview(preview, conv: conv, token: token, topic: topic, routingID: routingID),
                    routingID: routingID
                )
            } else {
                try await send(
                    PushRequests.newMessage(token: token, topic: topic, routingID: routingID),
                    routingID: routingID
                )
            }
        }
    }

    private func send<Message: APNSMessage>(_ request: APNSRequest<Message>, routingID: String) async throws {
        do {
            _ = try await client.send(request)
        } catch let error as APNSError {
            throw PushDeliveryError.fromAPNsError(error)
        } catch {
            throw PushDeliveryError.transport("\(error)")
        }
    }
}

/// APNs request construction (payload + headers) — pure and separate from the
/// client so tests can assert the exact wire shape without credentials
/// (APNSwift has no test transport). `APNsPushSender` only executes these.
enum PushRequests {
    /// Content-free alert (decision D2 fallback path): `apns-collapse-id` =
    /// routingID so a burst of hooks for one recipient coalesces into a
    /// single notification on the device (PLAN-v5 §5.5); `apns-expiration: 0`
    /// keeps the existing fire-once behaviour — a stale knock is useless,
    /// the app pulls from its relay on foreground anyway.
    static func newMessage(token: String, topic: String, routingID: String) -> APNSRequest<PushPayloads.NewMessageAPS> {
        APNSRequest(
            message: PushPayloads.newMessage(),
            deviceToken: token,
            pushType: .alert,
            expiration: .immediately,
            priority: .immediately,
            apnsID: nil,
            topic: topic,
            collapseID: routingID
        )
    }

    /// Alert carrying the sender's sealed preview (decision D2): same headers
    /// as the content-free alert.
    static func sealedPreview(
        _ preview: String,
        conv: String?,
        token: String,
        topic: String,
        routingID: String
    ) -> APNSRequest<PushPayloads.SealedPreviewAPS> {
        APNSRequest(
            message: PushPayloads.sealedPreview(preview, conv: conv),
            deviceToken: token,
            pushType: .alert,
            expiration: .immediately,
            priority: .immediately,
            apnsID: nil,
            topic: topic,
            collapseID: routingID
        )
    }

    /// VoIP ring headers: no collapse id (each ring must wake the device —
    /// merging rings would drop calls) and `apns-expiration: 0` — never
    /// deliver a stale ring (PLAN-v5 §5.5).
    static func incomingCall(token: String, topic: String, conv: String?) -> APNSRequest<PushPayloads.IncomingCallAPS> {
        APNSRequest(
            message: PushPayloads.incomingCall(conv: conv),
            deviceToken: token,
            pushType: .voip,
            expiration: .immediately,
            priority: .immediately,
            apnsID: nil,
            topic: topic,
            collapseID: nil
        )
    }
}

/// The only payloads this gateway ever sends (PLAN §8, M6 D5 / PLAN-v5 §5.5,
/// decision D2): fixed copy plus, at most, the sender's *sealed* notification
/// preview — an HPKE blob the gateway treats as opaque (never opened, never
/// logged) that only the recipient's Notification Service Extension can
/// decrypt — and a conversation id for notification taps. The app wakes and
/// background-pulls from its relay regardless.
enum PushPayloads {
    /// Preview cap in bytes: 3 KB keeps the alert payload far under Apple's
    /// 4 KB alert limit even with JSON overhead (routes drop longer ones).
    static let maxPreviewBytes = 3000
    /// Conversation-id cap in bytes: keeps the VoIP payload far under its
    /// 5,120-byte limit.
    static let maxConvBytes = 256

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

    /// Root-level `aps` payload for an alert carrying a sealed preview
    /// (decision D2): `mutable-content: 1` so iOS runs the Notification
    /// Service Extension, which decrypts the root-level `preview` and
    /// rewrites the alert. Title/body are the fallback text the system shows
    /// when decryption fails or the extension misses.
    struct SealedPreviewAPS: APNSMessage {
        struct APS: Encodable, Sendable {
            enum CodingKeys: String, CodingKey {
                case alert
                case sound
                case contentAvailable = "content-available"
                case mutableContent = "mutable-content"
            }

            let alert: APNSAlertNotificationContent
            let sound: APNSAlertNotificationSound
            let contentAvailable: Int
            let mutableContent: Int
        }

        enum CodingKeys: String, CodingKey {
            case aps
            case preview
            case conv
        }

        /// The sender's sealed preview — opaque base64, never logged.
        let preview: String
        /// Conversation id, so a notification tap can open the thread.
        let conv: String?
        let aps: APS
    }

    /// Root-level `aps` payload for VoIP: sound only, no alert, no badge —
    /// everything user-visible comes from CallKit after the app fetches its
    /// relay inbox. `conv` (when present) sits at the root so the VoIP
    /// handler can report the right call to CallKit.
    struct IncomingCallAPS: APNSMessage {
        struct APS: Encodable, Sendable {
            let sound: APNSAlertNotificationSound
        }

        enum CodingKeys: String, CodingKey {
            case aps
            case conv
        }

        let conv: String?
        let aps: APS
    }

    /// Title "New message", body "Open to fetch", default sound,
    /// `content-available: 1`, and no custom data fields — the wake-and-pull
    /// knock sent when the hook carries no (usable) preview.
    static func newMessage() -> NewMessageAPS {
        NewMessageAPS(
            aps: .init(
                alert: .init(title: .raw("New message"), body: .raw("Open to fetch")),
                sound: .default,
                contentAvailable: 1
            )
        )
    }

    /// Alert with a sealed preview: title "Meshage" / body "New message" as
    /// the fallback text, `mutable-content: 1` for the extension, and the
    /// opaque `preview` (+ optional `conv`) at the payload root.
    static func sealedPreview(_ preview: String, conv: String?) -> SealedPreviewAPS {
        SealedPreviewAPS(
            preview: preview,
            conv: conv,
            aps: .init(
                alert: .init(title: .raw("Meshage"), body: .raw("New message")),
                sound: .default,
                contentAvailable: 1,
                mutableContent: 1
            )
        )
    }

    /// Sound-only VoIP push (push type `voIP` is chosen by the request).
    static func incomingCall(conv: String?) -> IncomingCallAPS {
        IncomingCallAPS(conv: conv, aps: .init(sound: .default))
    }
}
