import MeshCore
import Foundation
import GRDB

/// GRDB record types (PLAN §9: append-only message log + outbox + contacts +
/// conversations + peers). `Contact` carries the per-contact dial state
/// (endpoint candidates + last-good) from PLAN §3.

/// Records: `Codable` + GRDB conformances. Queries use GRDB 7 closure style
/// (`filter { $0.field == value }`) — no Columns boilerplate needed.
struct Contact: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    /// Hex routing ID (fingerprint) — stable identity key.
    var routingID: String
    /// IdentityPublicBundle base64.
    var bundle: String
    var alias: String
    /// Preferred relay from their card (https).
    var relayURL: String?
    /// Endpoint hints JSON from card + endpoint updates.
    var endpointsJSON: String
    /// Last-good dial endpoint (kind/host/port) — tried first (PLAN §3).
    var lastGoodKind: String?
    var lastGoodHost: String?
    var lastGoodPort: Int?
    var tailscaleInvite: String?
    var isBlocked: Bool
    var addedAt: Double

    var identity: IdentityPublicBundle? { IdentityPublicBundle(base64: bundle) }

    var endpoints: [Endpoint] {
        get {
            guard let data = endpointsJSON.data(using: .utf8) else { return [] }
            return (try? JSONDecoder().decode([Endpoint].self, from: data)) ?? []
        }
        set {
            let data = (try? JSONEncoder().encode(newValue)) ?? Data()
            endpointsJSON = String(data: data, encoding: .utf8) ?? "[]"
        }
    }

    var lastGood: Endpoint? {
        guard let kind = lastGoodKind, let host = lastGoodHost, let port = lastGoodPort,
              let k = EndpointKind(rawValue: kind) else { return nil }
        return Endpoint(kind: k, host: host, port: port)
    }

    enum Columns {
        static let routingID = Column(CodingKeys.routingID)
        static let bundle = Column(CodingKeys.bundle)
        static let alias = Column(CodingKeys.alias)
        static let relayURL = Column(CodingKeys.relayURL)
        static let endpointsJSON = Column(CodingKeys.endpointsJSON)
        static let lastGoodKind = Column(CodingKeys.lastGoodKind)
        static let lastGoodHost = Column(CodingKeys.lastGoodHost)
        static let lastGoodPort = Column(CodingKeys.lastGoodPort)
        static let tailscaleInvite = Column(CodingKeys.tailscaleInvite)
        static let isBlocked = Column(CodingKeys.isBlocked)
        static let addedAt = Column(CodingKeys.addedAt)
    }
}

struct Conversation: Codable, Equatable, Identifiable, TableRecord, FetchableRecord, MutablePersistableRecord {
    var id: String
    /// Peer routing ID (1:1 MVP; groups are a later protocol extension).
    var peerRoutingID: String
    var title: String
    var isGroup: Bool
    var lastMessageAt: Double
    var unreadCount: Int
    /// Highest seq received from peer (gap detection watermark, PLAN §5/§9).
    var recvSeqWatermark: Int
    /// Next seq we will send.
    var sendSeq: Int
    /// Send-side ratchet chain key (base64) — advances per message (PLAN §6).
    var sendChain: String?
    /// Recv-side chain key (base64).
    var recvChain: String?
    var createdAt: Double

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let peerRoutingID = Column(CodingKeys.peerRoutingID)
        static let title = Column(CodingKeys.title)
        static let isGroup = Column(CodingKeys.isGroup)
        static let lastMessageAt = Column(CodingKeys.lastMessageAt)
        static let unreadCount = Column(CodingKeys.unreadCount)
        static let recvSeqWatermark = Column(CodingKeys.recvSeqWatermark)
        static let sendSeq = Column(CodingKeys.sendSeq)
        static let sendChain = Column(CodingKeys.sendChain)
        static let recvChain = Column(CodingKeys.recvChain)
        static let createdAt = Column(CodingKeys.createdAt)
    }
}

/// Append-only message log (PLAN §9). Plaintext persisted; wire layer stays E2E.
struct Message: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    enum Kind: String, Codable {
        case text
        case attachment
        case receipt
        case endpointUpdate = "endpoint-update"
        /// A ended call lives in the conversation timeline (M6): missed,
        /// declined, completed with duration — see `CallLog`.
        case callLog = "call-log"
    }

    var id: String
    var conv: String
    /// Sender routing ID hex.
    var senderRoutingID: String
    var seq: Int
    /// Sender timestamp ms.
    var ts: Double
    var kind: Kind
    var text: String?
    var attachmentJSON: String?
    /// Structured call-log payload for `.callLog` rows (M6); nil otherwise.
    var callJSON: String?
    /// "in" | "out"
    var direction: String
    /// MessageDeliveryState raw for out; "delivered"/"read" for in.
    var state: String
    var receivedAt: Double

    var isOutgoing: Bool { direction == "out" }
    var deliveryState: MessageDeliveryState? { MessageDeliveryState(rawValue: state) }
    var attachmentMeta: AttachmentMeta? {
        attachmentJSON.flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode(AttachmentMeta.self, from: $0) }
    }
    var callLog: CallLog? {
        callJSON.flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode(CallLog.self, from: $0) }
    }

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let conv = Column(CodingKeys.conv)
        static let senderRoutingID = Column(CodingKeys.senderRoutingID)
        static let seq = Column(CodingKeys.seq)
        static let ts = Column(CodingKeys.ts)
        static let kind = Column(CodingKeys.kind)
        static let text = Column(CodingKeys.text)
        static let attachmentJSON = Column(CodingKeys.attachmentJSON)
        static let callJSON = Column(CodingKeys.callJSON)
        static let direction = Column(CodingKeys.direction)
        static let state = Column(CodingKeys.state)
        static let receivedAt = Column(CodingKeys.receivedAt)
    }
}

/// Local record of one ended 1:1 call (M6), stored in `Message.callJSON`.
/// Never sent on the wire — each side writes its own entry at call end.
struct CallLog: Codable, Equatable {
    enum State: String, Codable {
        /// Connected; both sides hung up after media flowed.
        case completed
        /// Incoming call that was never answered (ring timeout / caller cancel).
        case missed
        /// Someone declined: the caller sees this when the peer rejects or
        /// answers busy; the declining side also writes `.declined`.
        case declined
        /// Outgoing call that never reached the peer (offline / no answer).
        case unavailable
        /// Media or signaling failed mid-call.
        case failed
    }

    /// Audio-only vs video call, for the bubble icon.
    var video: Bool
    var state: State
    /// Connected duration (0 when never connected).
    var durationMs: Int64

    var durationText: String {
        let totalSeconds = Int(durationMs / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Relay-path retries (PLAN §9, outbox contract PLAN-v5 §6.2). Carries the
/// sealed wire envelope so a retry resends identical bytes — same id, seq and
/// ciphertext, which the relay dedupes by envelope id.
struct OutboxItem: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    /// GRDB derives "outboxItem" from the type name; the migration creates "outbox".
    static let databaseTableName = "outbox"

    var messageID: String
    var conv: String
    var attempts: Int
    var nextRetryAt: Double
    var lastError: String?
    /// Sealed `Envelope.encoded()` bytes (nil = pre-v5 row, not resendable).
    var envelopeData: Data?

    enum Columns {
        static let messageID = Column(CodingKeys.messageID)
        static let conv = Column(CodingKeys.conv)
        static let attempts = Column(CodingKeys.attempts)
        static let nextRetryAt = Column(CodingKeys.nextRetryAt)
        static let lastError = Column(CodingKeys.lastError)
        static let envelopeData = Column(CodingKeys.envelopeData)
    }
}

/// Key-value settings (relay URL, pins, Tailscale invite…).
struct Setting: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    var key: String
    var value: String

    enum Columns {
        static let key = Column(CodingKeys.key)
        static let value = Column(CodingKeys.value)
    }
}
