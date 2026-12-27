import Foundation

/// A secondary device authorized by a primary (account) identity.
///
/// Secure Enclave keys are non-exportable, so a linked device cannot copy the
/// primary's private keys. Instead it generates its own identity key pair and
/// the primary signs this delegation binding `(primary, device, label,
/// issuedAt)`. Contacts verify the signature before accepting envelopes whose
/// `sender` is the linked device's bundle.
public struct DeviceDelegation: Codable, Sendable, Equatable, Hashable {
    /// Primary account identity bundle (base64).
    public var primary: String
    /// Linked device's own identity bundle (base64).
    public var device: String
    /// Human label, e.g. "Alice's iPad".
    public var label: String
    /// Issue time, ms since epoch.
    public var issuedAt: Int
    /// Primary's ECDSA-P256 signature (base64 DER) over `signingBytes()`.
    public var sig: String

    public init(primary: String, device: String, label: String, issuedAt: Int, sig: String) {
        self.primary = primary
        self.device = device
        self.label = label
        self.issuedAt = issuedAt
        self.sig = sig
    }

    public static let signingPrefix = "meshage-device-link-v1"

    /// Deterministic, length-prefixed bytes the primary identity signs.
    public func signingBytes() -> Data {
        var out = Data()
        func field(_ value: String) {
            let bytes = Data(value.utf8)
            out.append(UInt32(bytes.count).bigEndianBytes)
            out.append(bytes)
        }
        field(Self.signingPrefix)
        field(primary)
        field(device)
        field(label)
        field(String(issuedAt))
        return out
    }

    /// Sign a fresh delegation with the primary identity's keystore.
    public static func make(
        primaryKeystore: any IdentityKeystore,
        device: IdentityPublicBundle,
        label: String,
        issuedAt: Int = Int(Date().timeIntervalSince1970 * 1000)
    ) throws -> DeviceDelegation {
        var delegation = DeviceDelegation(
            primary: primaryKeystore.publicBundle.base64,
            device: device.base64,
            label: String(label.prefix(64)),
            issuedAt: issuedAt,
            sig: ""
        )
        let signature = try primaryKeystore.sign(delegation.signingBytes())
        delegation.sig = signature.base64EncodedString()
        return delegation
    }

    /// Verify the primary's signature and that both bundles are well-formed.
    public func verify() -> Bool {
        guard let primaryBundle = IdentityPublicBundle(base64: primary),
              let deviceBundle = IdentityPublicBundle(base64: device),
              deviceBundle.fingerprint != nil,
              let sigData = Data(base64Encoded: sig) else { return false }
        return primaryBundle.verify(signature: sigData, over: signingBytes())
    }

    public var primaryBundle: IdentityPublicBundle? { IdentityPublicBundle(base64: primary) }
    public var deviceBundle: IdentityPublicBundle? { IdentityPublicBundle(base64: device) }

    public var primaryRoutingID: String {
        primaryBundle?.fingerprint.map(\.hexString) ?? ""
    }

    public var deviceRoutingID: String {
        deviceBundle?.fingerprint.map(\.hexString) ?? ""
    }
}

/// Sent by a new device to the primary while linking: asks to be authorized
/// under `nonce` (the one-time code the primary put in its pairing QR).
public struct DeviceLinkRequest: Codable, Sendable, Equatable {
    /// New device's identity bundle (base64).
    public var device: String
    public var label: String
    public var nonce: String
    /// The new device's preferred relay URL (where the primary should route
    /// the welcome).
    public var relay: String?

    public init(device: String, label: String, nonce: String, relay: String? = nil) {
        self.device = device
        self.label = label
        self.nonce = nonce
        self.relay = relay
    }

    public var bundle: IdentityPublicBundle? { IdentityPublicBundle(base64: device) }
}

/// One device entry carried inside a synced contact (a contact's linked
/// device, or our own device list when bootstrapping).
public struct SyncedDevice: Codable, Sendable, Equatable {
    public var bundle: String
    public var label: String
    public var delegation: DeviceDelegation?

    public init(bundle: String, label: String, delegation: DeviceDelegation? = nil) {
        self.bundle = bundle
        self.label = label
        self.delegation = delegation
    }

    public var identity: IdentityPublicBundle? { IdentityPublicBundle(base64: bundle) }

    public var routingID: String {
        identity?.fingerprint.map(\.hexString) ?? ""
    }
}

/// A contact as sent to a newly linked device (welcome) or to our own linked
/// devices (contact-sync). Contains only what is needed to route and display.
public struct SyncedContact: Codable, Sendable, Equatable {
    public var alias: String
    public var bio: String?
    public var pub: String
    public var relay: String?
    public var relays: [String]?
    public var endpoints: [Endpoint]
    public var caps: [String]?
    public var verifiedAt: Double?
    public var customAlias: String?
    /// The contact's own linked devices (delegated bundles), when known.
    public var devices: [SyncedDevice]?

    public init(
        alias: String, bio: String? = nil, pub: String, relay: String? = nil,
        relays: [String]? = nil, endpoints: [Endpoint] = [], caps: [String]? = nil,
        verifiedAt: Double? = nil, customAlias: String? = nil, devices: [SyncedDevice]? = nil
    ) {
        self.alias = alias
        self.bio = bio
        self.pub = pub
        self.relay = relay
        self.relays = relays
        self.endpoints = endpoints
        self.caps = caps
        self.verifiedAt = verifiedAt
        self.customAlias = customAlias
        self.devices = devices
    }
}

/// QR payload the primary shows when linking a new device:
/// `{ v: 1, primary: <bundle b64>, relay: <url?>, nonce, label }`, encoded as
/// `meshage://link?d=<base64url(json)>`. Scanning it lets a new device ask the
/// primary to authorize it under the one-time `nonce`.
public struct DeviceLinkInvite: Codable, Sendable, Equatable {
    public var v: Int
    /// Primary account identity bundle (base64).
    public var primary: String
    /// Primary's relay URL (where the new device should connect + send its
    /// request).
    public var relay: String?
    /// One-time pairing nonce.
    public var nonce: String
    /// Suggested label for the new device.
    public var label: String?

    public init(primary: String, relay: String? = nil, nonce: String, label: String? = nil) {
        self.v = 1
        self.primary = primary
        self.relay = relay
        self.nonce = nonce
        self.label = label
    }

    public var primaryBundle: IdentityPublicBundle? { IdentityPublicBundle(base64: primary) }

    /// `meshage://link?d=<base64url(json)>`.
    public func encodedPayload() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = (try? encoder.encode(self)) ?? Data()
        let b64 = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "meshage://link?d=\(b64)"
    }

    /// Parse a scanned/pasted invite payload. Returns nil for anything else.
    public static func parse(_ raw: String) -> DeviceLinkInvite? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("meshage://link") else { return nil }
        guard let url = URL(string: trimmed),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let d = components.queryItems?.first(where: { $0.name == "d" })?.value else { return nil }
        var b64 = d.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let invite = try? JSONDecoder().decode(DeviceLinkInvite.self, from: data),
              invite.v == 1,
              invite.primaryBundle != nil,
              !invite.nonce.isEmpty else { return nil }
        return invite
    }
}

/// One message in a history backfill sent to a newly linked device.
public struct SyncedMessage: Codable, Sendable, Equatable {
    /// Canonical message id (shared across devices).
    public var id: String
    /// Sender's account routing id (hex).
    public var sender: String
    /// Sending device routing id when it differed from the account id.
    public var senderDevice: String?
    public var seq: Int
    public var ts: Double
    /// App message kind raw value ("text", "attachment").
    public var kind: String
    public var text: String?
    public var attachmentJSON: String?
    /// "in" | "out"
    public var direction: String
    public var state: String
    public var replyTo: String?
    public var editedAt: Double?
    public var deletedAt: Double?
    public var expiresAt: Double?

    public init(
        id: String, sender: String, senderDevice: String? = nil, seq: Int, ts: Double,
        kind: String, text: String? = nil, attachmentJSON: String? = nil,
        direction: String, state: String, replyTo: String? = nil,
        editedAt: Double? = nil, deletedAt: Double? = nil, expiresAt: Double? = nil
    ) {
        self.id = id
        self.sender = sender
        self.senderDevice = senderDevice
        self.seq = seq
        self.ts = ts
        self.kind = kind
        self.text = text
        self.attachmentJSON = attachmentJSON
        self.direction = direction
        self.state = state
        self.replyTo = replyTo
        self.editedAt = editedAt
        self.deletedAt = deletedAt
        self.expiresAt = expiresAt
    }
}

/// `history-sync` payload: a bounded batch of recent messages for one 1:1
/// conversation (`peer`) or one group (`groupID`), re-sealed from the primary
/// to a newly linked device over their pairwise ratchet.
public struct HistorySyncPayload: Codable, Sendable, Equatable {
    /// Peer account routing id for a 1:1 conversation.
    public var peer: String?
    /// Shared group id for a group conversation.
    public var groupID: String?
    public var messages: [SyncedMessage]

    public init(peer: String? = nil, groupID: String? = nil, messages: [SyncedMessage]) {
        self.peer = peer
        self.groupID = groupID
        self.messages = messages
    }
}

/// `device-link` payload. Three actions:
/// - `link`: primary → contacts, announcing a newly linked device.
/// - `revoke`: primary → contacts, withdrawing a linked device.
/// - `welcome`: primary → the new device, bootstrapping its account state.
public struct DeviceLinkPayload: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case link
        case revoke
        case welcome
    }

    public var action: Action
    public var delegation: DeviceDelegation
    /// For `welcome`: the account's display name / bio.
    public var accountAlias: String?
    public var accountBio: String?
    /// For `welcome`: every active delegation (including the new device's).
    public var devices: [DeviceDelegation]?
    /// For `welcome`: the primary's current contacts.
    public var contacts: [SyncedContact]?
    /// For `welcome`: the account's relay URLs (primary first).
    public var relays: [String]?

    public init(
        action: Action, delegation: DeviceDelegation,
        accountAlias: String? = nil, accountBio: String? = nil,
        devices: [DeviceDelegation]? = nil, contacts: [SyncedContact]? = nil,
        relays: [String]? = nil
    ) {
        self.action = action
        self.delegation = delegation
        self.accountAlias = accountAlias
        self.accountBio = accountBio
        self.devices = devices
        self.contacts = contacts
        self.relays = relays
    }
}
