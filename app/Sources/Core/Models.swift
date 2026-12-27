import MeshCore
import Foundation
import GRDB

/// GRDB record types (PLAN §9: append-only message log + outbox + contacts +
/// conversations + peers). `Contact` carries the per-contact dial state
/// (endpoint candidates + last-good) from PLAN §3.
///
/// Records: `Codable` + GRDB conformances. Queries use GRDB 7 closure style
/// (`filter { $0.field == value }`) — no Columns boilerplate needed.

struct Contact: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    /// Hex routing ID (fingerprint) — stable identity key.
    var routingID: String
    /// IdentityPublicBundle base64.
    var bundle: String
    var alias: String
    /// Short profile bio shared on the card or via profile updates.
    var bio: String?
    /// Name the user gave this contact (contact rename); nil = use `alias`.
    var customAlias: String?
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
    /// Capability strings (`Capability`) the contact's card advertised, as a
    /// JSON array. Empty for contacts added before cards carried `caps`.
    var capsJSON: String
    /// When the user last compared safety numbers in person (0 = never).
    var verifiedAt: Double

    /// The name shown in lists and bubbles.
    var displayName: String {
        let custom = customAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom, !custom.isEmpty { return custom }
        return alias
    }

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

    /// Capabilities the peer has advertised or demonstrated on the wire.
    var capabilities: PeerCapabilities {
        get { PeerCapabilities(json: capsJSON) }
        set { capsJSON = newValue.json }
    }

    var lastGood: Endpoint? {
        guard let kind = lastGoodKind, let host = lastGoodHost, let port = lastGoodPort,
              let k = EndpointKind(rawValue: kind) else { return nil }
        return Endpoint(kind: k, host: host, port: port)
    }

    init(
        routingID: String,
        bundle: String,
        alias: String,
        relayURL: String?,
        endpointsJSON: String,
        tailscaleInvite: String?,
        isBlocked: Bool,
        addedAt: Double,
        customAlias: String? = nil,
        capsJSON: String = "[]",
        verifiedAt: Double = 0,
        bio: String? = nil
    ) {
        self.routingID = routingID
        self.bundle = bundle
        self.alias = alias
        self.bio = bio
        self.customAlias = customAlias
        self.relayURL = relayURL
        self.endpointsJSON = endpointsJSON
        self.tailscaleInvite = tailscaleInvite
        self.isBlocked = isBlocked
        self.addedAt = addedAt
        self.capsJSON = capsJSON
        self.verifiedAt = verifiedAt
    }

    enum Columns {
        static let routingID = Column(CodingKeys.routingID)
        static let bundle = Column(CodingKeys.bundle)
        static let alias = Column(CodingKeys.alias)
        static let customAlias = Column(CodingKeys.customAlias)
        static let relayURL = Column(CodingKeys.relayURL)
        static let endpointsJSON = Column(CodingKeys.endpointsJSON)
        static let lastGoodKind = Column(CodingKeys.lastGoodKind)
        static let lastGoodHost = Column(CodingKeys.lastGoodHost)
        static let lastGoodPort = Column(CodingKeys.lastGoodPort)
        static let tailscaleInvite = Column(CodingKeys.tailscaleInvite)
        static let isBlocked = Column(CodingKeys.isBlocked)
        static let addedAt = Column(CodingKeys.addedAt)
        static let capsJSON = Column(CodingKeys.capsJSON)
        static let verifiedAt = Column(CodingKeys.verifiedAt)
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
    /// Pinned to the top of the conversation list.
    var isPinned: Bool
    /// No notification sound/badge until this Unix time (0 = never muted;
    /// `Conversation.mutedForever` = until the user unmutes).
    var mutedUntil: Double
    /// Unsent text, restored when the thread is reopened.
    var draft: String?
    /// Disappearing-message timer in seconds (0 = off), agreed in-thread.
    var disappearSeconds: Int

    static let mutedForever: Double = 4_102_444_800 // 2100-01-01

    var isMuted: Bool { mutedUntil > Date().timeIntervalSince1970 }

    init(
        id: String,
        peerRoutingID: String,
        title: String,
        isGroup: Bool,
        lastMessageAt: Double,
        unreadCount: Int,
        recvSeqWatermark: Int,
        sendSeq: Int,
        sendChain: String?,
        recvChain: String?,
        createdAt: Double,
        isPinned: Bool = false,
        mutedUntil: Double = 0,
        draft: String? = nil,
        disappearSeconds: Int = 0
    ) {
        self.id = id
        self.peerRoutingID = peerRoutingID
        self.title = title
        self.isGroup = isGroup
        self.lastMessageAt = lastMessageAt
        self.unreadCount = unreadCount
        self.recvSeqWatermark = recvSeqWatermark
        self.sendSeq = sendSeq
        self.sendChain = sendChain
        self.recvChain = recvChain
        self.createdAt = createdAt
        self.isPinned = isPinned
        self.mutedUntil = mutedUntil
        self.draft = draft
        self.disappearSeconds = disappearSeconds
    }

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
        static let isPinned = Column(CodingKeys.isPinned)
        static let mutedUntil = Column(CodingKeys.mutedUntil)
        static let draft = Column(CodingKeys.draft)
        static let disappearSeconds = Column(CodingKeys.disappearSeconds)
    }
}

/// Append-only message log (PLAN §9). Plaintext persisted; wire layer stays E2E.
struct Message: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    enum Kind: String, Codable {
        case text
        case attachment
        case receipt
        case endpointUpdate = "endpoint-update"
        /// An ended call lives in the conversation timeline (M6): missed,
        /// declined, completed with duration — see `CallLog`.
        case callLog = "call-log"
        /// A position the peer sent but this device never managed to decrypt:
        /// shown as a "messages may be missing" divider, never re-fetched.
        case gap
        /// A local notice line ("disappearing messages turned off"), no wire
        /// form of its own — the payload that caused it has the seq.
        case system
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
    /// Message id this one replies to (thread structure).
    var replyTo: String?
    /// Sender timestamp of the last edit (nil = never edited).
    var editedAt: Double?
    /// When the sender withdrew this message for everyone (nil = standing).
    var deletedAt: Double?
    /// When this row should be purged locally (disappearing messages).
    var expiresAt: Double?

    var isOutgoing: Bool { direction == "out" }
    var deliveryState: MessageDeliveryState? { MessageDeliveryState(rawValue: state) }
    var attachmentMeta: AttachmentMeta? {
        attachmentJSON.flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode(AttachmentMeta.self, from: $0) }
    }
    var callLog: CallLog? {
        callJSON.flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode(CallLog.self, from: $0) }
    }

    init(
        id: String,
        conv: String,
        senderRoutingID: String,
        seq: Int,
        ts: Double,
        kind: Kind,
        text: String?,
        attachmentJSON: String?,
        callJSON: String?,
        direction: String,
        state: String,
        receivedAt: Double,
        replyTo: String? = nil,
        editedAt: Double? = nil,
        deletedAt: Double? = nil,
        expiresAt: Double? = nil
    ) {
        self.id = id
        self.conv = conv
        self.senderRoutingID = senderRoutingID
        self.seq = seq
        self.ts = ts
        self.kind = kind
        self.text = text
        self.attachmentJSON = attachmentJSON
        self.callJSON = callJSON
        self.direction = direction
        self.state = state
        self.receivedAt = receivedAt
        self.replyTo = replyTo
        self.editedAt = editedAt
        self.deletedAt = deletedAt
        self.expiresAt = expiresAt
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
        static let replyTo = Column(CodingKeys.replyTo)
        static let editedAt = Column(CodingKeys.editedAt)
        static let deletedAt = Column(CodingKeys.deletedAt)
        static let expiresAt = Column(CodingKeys.expiresAt)
    }
}

/// One emoji reaction by one participant on one message.
struct Reaction: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    var messageID: String
    var senderRoutingID: String
    var emoji: String
    var ts: Double

    init(messageID: String, senderRoutingID: String, emoji: String, ts: Double) {
        self.messageID = messageID
        self.senderRoutingID = senderRoutingID
        self.emoji = emoji
        self.ts = ts
    }

    enum Columns {
        static let messageID = Column(CodingKeys.messageID)
        static let senderRoutingID = Column(CodingKeys.senderRoutingID)
        static let emoji = Column(CodingKeys.emoji)
        static let ts = Column(CodingKeys.ts)
    }
}

/// A message from someone who is not (yet) a contact (message requests). The
/// whole envelope is kept so accepting replays it through the normal receive
/// path — ratchet position, dedupe and receipts behave exactly as if it had
/// arrived after the contact was added.
struct MessageRequest: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "message_request"

    /// Envelope id.
    var id: String
    var senderRoutingID: String
    /// Sender bundle (base64) as presented on the envelope.
    var senderBundle: String
    var envelopeData: Data
    /// Decrypted snippet for the request cell ("" for attachments).
    var preview: String
    var ts: Double

    init(id: String, senderRoutingID: String, senderBundle: String, envelopeData: Data, preview: String, ts: Double) {
        self.id = id
        self.senderRoutingID = senderRoutingID
        self.senderBundle = senderBundle
        self.envelopeData = envelopeData
        self.preview = preview
        self.ts = ts
    }

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let senderRoutingID = Column(CodingKeys.senderRoutingID)
        static let senderBundle = Column(CodingKeys.senderBundle)
        static let envelopeData = Column(CodingKeys.envelopeData)
        static let preview = Column(CodingKeys.preview)
        static let ts = Column(CodingKeys.ts)
    }
}

/// A skipped receive-ratchet position (PLAN-v5 §6.3): chain keys for seqs the
/// peer sent past, kept so a late message inside the gap still decrypts. The
/// hash ratchet is forward-only; without the stash a late arrival is lost.
struct GapChain: Codable, Equatable, TableRecord, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "gap_chain"

    var conv: String
    var seq: Int
    var chain: Data

    init(conv: String, seq: Int, chain: Data) {
        self.conv = conv
        self.seq = seq
        self.chain = chain
    }

    enum Columns {
        static let conv = Column(CodingKeys.conv)
        static let seq = Column(CodingKeys.seq)
        static let chain = Column(CodingKeys.chain)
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
