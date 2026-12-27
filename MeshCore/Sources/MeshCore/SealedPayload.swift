import Foundation

/// Everything that travels inside an encrypted message body. Relays never see
/// any of this — `Envelope.body` is `SealedBody.base64` of a sealed `InnerPayload`.
///
/// Payload kinds are additive and decode leniently: a kind this build does not
/// know becomes `Kind.unknown`, so the app can ack and show a placeholder
/// instead of failing the whole message. Senders gate newer kinds on the
/// peer's advertised capabilities (`Capability`) so unupdated peers never
/// receive what they cannot parse.
public struct InnerPayload: Codable, Sendable, Equatable {
    public enum Kind: Sendable, Hashable {
        case text
        case attachmentMeta
        case receipt
        case endpointUpdate
        /// Add or remove an emoji reaction to a message (`reaction`).
        case reaction
        /// Delete a previously sent message for everyone (`delete`).
        case delete
        /// Replace the text of a previously sent message (`edit`).
        case edit
        /// The sender's identity moved to a new device (`identity-handoff`).
        case identityHandoff
        /// Change the conversation's disappearing-message timer (`disappear`).
        case disappear
        /// Group membership / name sync for fan-out groups (`group-info`).
        case groupInfo
        /// Linked device announcement / revocation / welcome (`device-link`).
        case deviceLink
        /// A new device asking the primary to authorize it (`device-link-request`).
        case deviceLinkRequest
        /// Contact list sync to our own linked devices (`contact-sync`).
        case contactSync
        /// Recent conversation history backfill to a newly linked device.
        case historySync
        /// The sender's profile changed (alias and/or bio) (`profile`).
        case profile
        /// A kind this build does not know.
        case unknown(String)

        public var rawValue: String {
            switch self {
            case .text: return "text"
            case .attachmentMeta: return "attachment-meta"
            case .receipt: return "receipt"
            case .endpointUpdate: return "endpoint-update"
            case .reaction: return "reaction"
            case .delete: return "delete"
            case .edit: return "edit"
            case .identityHandoff: return "identity-handoff"
            case .disappear: return "disappear"
            case .groupInfo: return "group-info"
            case .deviceLink: return "device-link"
            case .deviceLinkRequest: return "device-link-request"
            case .contactSync: return "contact-sync"
            case .historySync: return "history-sync"
            case .profile: return "profile"
            case let .unknown(raw): return raw
            }
        }

        public init(rawValue: String) {
            switch rawValue {
            case "text": self = .text
            case "attachment-meta": self = .attachmentMeta
            case "receipt": self = .receipt
            case "endpoint-update": self = .endpointUpdate
            case "reaction": self = .reaction
            case "delete": self = .delete
            case "edit": self = .edit
            case "identity-handoff": self = .identityHandoff
            case "disappear": self = .disappear
            case "group-info": self = .groupInfo
            case "device-link": self = .deviceLink
            case "device-link-request": self = .deviceLinkRequest
            case "contact-sync": self = .contactSync
            case "history-sync": self = .historySync
            case "profile": self = .profile
            default: self = .unknown(rawValue)
            }
        }

        public var isKnown: Bool {
            if case .unknown = self { return false }
            return true
        }
    }

    /// What kind of payload this is.
    public var kind: Kind
    /// Plaintext for `.text` (and the new text for `.edit`).
    public var text: String?
    /// Attachment metadata for `.attachmentMeta`.
    public var attachment: AttachmentMeta?
    /// Receipt payload for `.receipt`.
    public var receipt: ReceiptPayload?
    /// Fresh endpoints for `.endpointUpdate` (endpoint churn, PLAN §3).
    public var endpoints: [Endpoint]?
    /// Message id this message replies to (text / attachment).
    public var replyTo: String?
    /// Reaction payload for `.reaction`.
    public var reaction: ReactionPayload?
    /// Remote-delete payload for `.delete`.
    public var delete: DeletePayload?
    /// Edit payload for `.edit`.
    public var edit: EditPayload?
    /// Identity handoff payload for `.identityHandoff`.
    public var handoff: IdentityHandoffPayload?
    /// Disappearing-message timer for `.disappear`.
    public var disappear: DisappearingTimer?
    /// Group state for `.groupInfo`.
    public var group: GroupInfoPayload?
    /// Shared group id (UUID string) for any payload that belongs to a
    /// fan-out group conversation. Nil for 1:1 payloads.
    public var groupID: String?
    /// Stable message id shared by every fan-out copy of one group message,
    /// so reactions/edits/deletes/receipts can name the same message on every
    /// member's device even though each copy has its own envelope id.
    public var groupMessageID: String?
    /// Profile update for `.profile`.
    public var profile: ProfilePayload?
    /// Linked-device announcement/revocation/welcome for `.deviceLink`.
    public var deviceLink: DeviceLinkPayload?
    /// Pairing request from a new device for `.deviceLinkRequest`.
    public var deviceLinkRequest: DeviceLinkRequest?
    /// Contact list for `.contactSync` (our own linked devices only).
    public var contacts: [SyncedContact]?
    /// History batch for `.historySync` (newly linked device only).
    public var history: HistorySyncPayload?
    /// Present on payloads sent from a linked (secondary) device: the primary's
    /// signed authorization, so receivers who missed `device-link` can verify
    /// and register the device on first contact.
    public var deviceDelegation: DeviceDelegation?
    /// On self-sync copies (a linked device → our other devices): routing id
    /// of the conversation's peer (the recipient of the original message).
    public var syncPeer: String?

    enum CodingKeys: String, CodingKey {
        case kind, text, attachment, receipt, endpoints, replyTo
        case reaction, delete, edit, handoff, disappear, group, profile
        case groupID, groupMessageID
        case deviceLink, deviceLinkRequest, contacts, deviceDelegation, syncPeer, history
    }

    public init(text: String) {
        self.kind = .text
        self.text = text
    }

    public init(attachment: AttachmentMeta) {
        self.kind = .attachmentMeta
        self.attachment = attachment
    }

    public init(receipt: ReceiptPayload) {
        self.kind = .receipt
        self.receipt = receipt
    }

    public init(endpoints: [Endpoint]) {
        self.kind = .endpointUpdate
        self.endpoints = endpoints
    }

    public init(reaction: ReactionPayload) {
        self.kind = .reaction
        self.reaction = reaction
    }

    public init(delete: DeletePayload) {
        self.kind = .delete
        self.delete = delete
    }

    public init(edit: EditPayload) {
        self.kind = .edit
        self.edit = edit
    }

    public init(handoff: IdentityHandoffPayload) {
        self.kind = .identityHandoff
        self.handoff = handoff
    }

    public init(disappear: DisappearingTimer) {
        self.kind = .disappear
        self.disappear = disappear
    }

    public init(group: GroupInfoPayload) {
        self.kind = .groupInfo
        self.group = group
    }

    public init(profile: ProfilePayload) {
        self.kind = .profile
        self.profile = profile
    }

    public init(deviceLink: DeviceLinkPayload) {
        self.kind = .deviceLink
        self.deviceLink = deviceLink
    }

    public init(deviceLinkRequest: DeviceLinkRequest) {
        self.kind = .deviceLinkRequest
        self.deviceLinkRequest = deviceLinkRequest
    }

    public init(contacts: [SyncedContact]) {
        self.kind = .contactSync
        self.contacts = contacts
    }

    public init(history: HistorySyncPayload) {
        self.kind = .historySync
        self.history = history
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = Kind(rawValue: try container.decode(String.self, forKey: .kind))
        text = try container.decodeIfPresent(String.self, forKey: .text)
        attachment = try container.decodeIfPresent(AttachmentMeta.self, forKey: .attachment)
        receipt = try container.decodeIfPresent(ReceiptPayload.self, forKey: .receipt)
        endpoints = try container.decodeIfPresent([Endpoint].self, forKey: .endpoints)
        replyTo = try container.decodeIfPresent(String.self, forKey: .replyTo)
        reaction = try container.decodeIfPresent(ReactionPayload.self, forKey: .reaction)
        delete = try container.decodeIfPresent(DeletePayload.self, forKey: .delete)
        edit = try container.decodeIfPresent(EditPayload.self, forKey: .edit)
        handoff = try container.decodeIfPresent(IdentityHandoffPayload.self, forKey: .handoff)
        disappear = try container.decodeIfPresent(DisappearingTimer.self, forKey: .disappear)
        group = try container.decodeIfPresent(GroupInfoPayload.self, forKey: .group)
        groupID = try container.decodeIfPresent(String.self, forKey: .groupID)
        groupMessageID = try container.decodeIfPresent(String.self, forKey: .groupMessageID)
        profile = try container.decodeIfPresent(ProfilePayload.self, forKey: .profile)
        deviceLink = try container.decodeIfPresent(DeviceLinkPayload.self, forKey: .deviceLink)
        deviceLinkRequest = try container.decodeIfPresent(DeviceLinkRequest.self, forKey: .deviceLinkRequest)
        contacts = try container.decodeIfPresent([SyncedContact].self, forKey: .contacts)
        history = try container.decodeIfPresent(HistorySyncPayload.self, forKey: .history)
        deviceDelegation = try container.decodeIfPresent(DeviceDelegation.self, forKey: .deviceDelegation)
        syncPeer = try container.decodeIfPresent(String.self, forKey: .syncPeer)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind.rawValue, forKey: .kind)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(attachment, forKey: .attachment)
        try container.encodeIfPresent(receipt, forKey: .receipt)
        try container.encodeIfPresent(endpoints, forKey: .endpoints)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        try container.encodeIfPresent(reaction, forKey: .reaction)
        try container.encodeIfPresent(delete, forKey: .delete)
        try container.encodeIfPresent(edit, forKey: .edit)
        try container.encodeIfPresent(handoff, forKey: .handoff)
        try container.encodeIfPresent(disappear, forKey: .disappear)
        try container.encodeIfPresent(group, forKey: .group)
        try container.encodeIfPresent(groupID, forKey: .groupID)
        try container.encodeIfPresent(groupMessageID, forKey: .groupMessageID)
        try container.encodeIfPresent(profile, forKey: .profile)
        try container.encodeIfPresent(deviceLink, forKey: .deviceLink)
        try container.encodeIfPresent(deviceLinkRequest, forKey: .deviceLinkRequest)
        try container.encodeIfPresent(contacts, forKey: .contacts)
        try container.encodeIfPresent(history, forKey: .history)
        try container.encodeIfPresent(deviceDelegation, forKey: .deviceDelegation)
        try container.encodeIfPresent(syncPeer, forKey: .syncPeer)
    }
}

/// Metadata announcing an encrypted attachment whose encrypted bytes live in
/// relay blob storage (or were already delivered as chunks on a direct link).
public struct AttachmentMeta: Codable, Sendable, Equatable {
    /// Client-generated blob identifier (UUID string).
    public var blobID: String
    /// Suggested display name.
    public var name: String
    /// MIME type.
    public var mimeType: String
    /// Total plaintext size in bytes.
    public var size: Int
    /// SHA-256 of the *encrypted* blob, so each side can verify assembled chunks.
    public var sha256: String
    /// Random per-blob AES-256 content key (base64), sealed inside this
    /// message. Present on new attachments; absent on legacy ones, whose key
    /// derives from the pairwise static secret instead (no forward secrecy).
    public var key: String?
    /// Playback duration in ms for audio / video attachments.
    public var durationMs: Int?

    public init(blobID: String, name: String, mimeType: String, size: Int, sha256: String, key: String? = nil, durationMs: Int? = nil) {
        self.blobID = blobID
        self.name = name
        self.mimeType = mimeType
        self.size = size
        self.sha256 = sha256
        self.key = key
        self.durationMs = durationMs
    }
}

/// Delivery / read receipt: which messages and which state. Sealed receipts
/// travel like any message over a relay; the legacy unsealed form is
/// direct-only. `messageIDs` carries a batch (one receipt for many messages);
/// `messageID` is the single-message form older peers understand.
public struct ReceiptPayload: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case delivered
        case read
    }

    public var messageID: String
    public var state: State
    /// Additional message ids this receipt covers, beyond `messageID`.
    public var messageIDs: [String]?

    public init(messageID: String, state: State, messageIDs: [String]? = nil) {
        self.messageID = messageID
        self.state = state
        self.messageIDs = messageIDs
    }

    /// Every id this receipt covers, deduplicated, `messageID` first.
    public var allMessageIDs: [String] {
        var seen: Set<String> = [messageID]
        var out = [messageID]
        for id in messageIDs ?? [] where seen.insert(id).inserted {
            out.append(id)
        }
        return out
    }

    public static func covering(_ ids: [String], state: State) -> ReceiptPayload {
        guard let first = ids.first else {
            return ReceiptPayload(messageID: "", state: state)
        }
        return ReceiptPayload(messageID: first, state: state, messageIDs: Array(ids.dropFirst()))
    }
}

/// One emoji reaction on one message. An empty `emoji` removes the reaction.
public struct ReactionPayload: Codable, Sendable, Equatable {
    public var messageID: String
    public var emoji: String

    public init(messageID: String, emoji: String) {
        self.messageID = messageID
        self.emoji = emoji
    }
}

/// Remote delete: the sender withdraws `messageID` for everyone.
public struct DeletePayload: Codable, Sendable, Equatable {
    public var messageID: String

    public init(messageID: String) {
        self.messageID = messageID
    }
}

/// Edit: replace `messageID`'s text with `text`.
public struct EditPayload: Codable, Sendable, Equatable {
    public var messageID: String
    public var text: String

    public init(messageID: String, text: String) {
        self.messageID = messageID
        self.text = text
    }
}

/// Profile update: the sender's display alias and/or bio changed. Sent as a
/// sealed control payload (consumes a seq like reactions/edits) to contacts
/// that advertise `profile-1`. Cosmetic metadata, authenticated by the
/// enclosing envelope signature; never includes private keys or endpoints.
public struct ProfilePayload: Codable, Sendable, Equatable {
    /// New display alias (1...64 chars when present).
    public var alias: String?
    /// New bio (`""` clears; ≤140 chars when present; nil = unchanged).
    public var bio: String?

    public init(alias: String? = nil, bio: String? = nil) {
        self.alias = alias
        self.bio = bio
    }
}

/// Identity handoff: sent from the OLD identity, sealed to each contact, it
/// names the successor bundle so contacts can re-link the conversation
/// history without the old key ever leaving its Secure Enclave.
public struct IdentityHandoffPayload: Codable, Sendable, Equatable {
    /// The new identity's `IdentityPublicBundle.base64`.
    public var pub: String

    public init(pub: String) {
        self.pub = pub
    }

    public var successor: IdentityPublicBundle? { IdentityPublicBundle(base64: pub) }
}

/// Disappearing-message timer for a conversation. `seconds == 0` turns it off.
public struct DisappearingTimer: Codable, Sendable, Equatable {
    public var seconds: Int

    public init(seconds: Int) {
        self.seconds = seconds
    }

    public static let off = DisappearingTimer(seconds: 0)
}

/// Group state for fan-out groups: the member bundles each member needs to
/// seal to, distributed pairwise by whoever changes the membership.
///
/// Fan-out design (PLAN §6, M4): every group message is sealed to each member
/// over that member's existing pairwise ratchet — one envelope per recipient —
/// so the relay never learns group membership from ciphertext and there is no
/// long-lived group key to rotate. `members` always includes the sender (self)
/// as well, so a newly invited member can fan out without another round trip.
public struct GroupInfoPayload: Codable, Sendable, Equatable {
    public struct Member: Codable, Sendable, Equatable {
        public var alias: String
        public var pub: String
        /// Preferred relay URL from the member's card, when known — lets
        /// every member route fan-out copies to the right inbox.
        public var relay: String?
        /// The member's linked devices (delegations signed by their primary),
        /// so fan-out reaches every device they use. Additive/optional.
        public var devices: [DeviceDelegation]?

        public init(alias: String, pub: String, relay: String? = nil, devices: [DeviceDelegation]? = nil) {
            self.alias = alias
            self.pub = pub
            self.relay = relay
            self.devices = devices
        }

        public var identity: IdentityPublicBundle? { IdentityPublicBundle(base64: pub) }

        /// Hex routing id derived from the bundle (empty when malformed).
        public var routingID: String {
            guard let identity, let fp = identity.fingerprint else { return "" }
            return fp.hexString
        }
    }

    /// Shared group identifier (UUID string). Constant across revisions.
    public var id: String
    /// Monotonic revision; members ignore state older than what they hold.
    public var revision: Int
    public var name: String
    public var members: [Member]

    public init(id: String = UUID().uuidString, revision: Int, name: String, members: [Member]) {
        self.id = id
        self.revision = revision
        self.name = name
        self.members = members
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        revision = try container.decode(Int.self, forKey: .revision)
        name = try container.decode(String.self, forKey: .name)
        members = try container.decode([Member].self, forKey: .members)
    }

    enum CodingKeys: String, CodingKey {
        case id, revision, name, members
    }
}

// MARK: - Seal / open helpers

public extension IdentityKeystore {
    /// Seal an `InnerPayload` for a conversation peer.
    func seal(payload: InnerPayload, to recipient: IdentityPublicBundle) throws -> SealedBody {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(payload)
        return try seal(plaintext, to: recipient, info: ChatCiphersuite.info("message"))
    }

    /// Open a sealed body back into an `InnerPayload`.
    func openPayload(_ body: SealedBody) throws -> InnerPayload {
        let plaintext = try open(body, info: ChatCiphersuite.info("message"))
        return try JSONDecoder().decode(InnerPayload.self, from: plaintext)
    }
}
