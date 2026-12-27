import Crypto
import Foundation

/// The notification text for one message, sealed end-to-end and copied by the
/// relay into the push (PLAN-v5 §6.4 / decision D2). HPKE base mode to the
/// recipient's static agreement key under its own context ("meshage/<v>/push"),
/// so a push gateway, APNs and the relay all carry opaque bytes. The extension
/// that decrypts it never opens the message database or touches a ratchet.
///
/// Confidentiality is not enough on its own: HPKE base mode encrypts to a
/// *public* key, so anyone holding the recipient's contact card — the relay
/// included — could seal a preview of their own choosing to it. The sender
/// therefore signs the preview (`sender` = signing bundle, `sig` over
/// `signingBytes()`); openers check the signature and refuse an unsigned or
/// forged preview. What a malicious relay can still do is recorded in the
/// threat model: drop a preview, or replay an old signed one — it cannot
/// produce new text under the sender's name.
public struct PushPreview: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case text
        case photo
        case file
        case call
    }

    /// Envelope id this preview belongs to.
    public var id: String
    /// Sender display name, as the sender asserts it.
    public var title: String
    /// Text snippet, or a noun for attachments ("Photo", "File").
    public var body: String
    public var kind: Kind
    /// Thread key the opener can navigate to without the database: the
    /// SENDER's routing id (a conversation id is local to each device, so the
    /// sender's own id would mean nothing on the receiver side).
    public var conv: String?
    /// The sender's signing bundle (base64) — set by `PushPreviewCodec.seal`.
    public var sender: String?
    /// ECDSA-P256 signature by `sender` over `signingBytes()` — set by `seal`.
    public var sig: Data?

    public init(id: String, title: String, body: String, kind: Kind, conv: String?) {
        self.id = id
        self.title = title
        self.body = body
        self.kind = kind
        self.conv = conv
    }

    /// Deterministic, length-prefixed encoding of the content fields (no
    /// separator ambiguity): id, title, body, kind, conv.
    public func signingBytes() -> Data {
        var out = Data()
        func field(_ string: String) {
            let bytes = Data(string.utf8)
            var length = UInt32(bytes.count).bigEndian
            out.append(Data(bytes: &length, count: 4))
            out.append(bytes)
        }
        field(id)
        field(title)
        field(body)
        field(kind.rawValue)
        field(conv ?? "")
        return out
    }

    /// True when `sig` is a valid signature by `sender` over `signingBytes()`.
    public func verifySignature() -> Bool {
        guard let sender, let sig, let bundle = IdentityPublicBundle(base64: sender) else { return false }
        return bundle.verify(signature: sig, over: signingBytes())
    }

    /// The routing id of the signing identity (nil when `sender` is absent or
    /// malformed).
    public var senderRoutingID: String? {
        guard let bundle = sender.flatMap(IdentityPublicBundle.init(base64:)), bundle.fingerprint != nil else { return nil }
        return Fingerprint.routingID(for: bundle)
    }

    /// Self-consistent attribution: a valid signature by `sender`, and `conv`
    /// names that same identity's routing id (the recipient's thread key).
    /// Anyone can seal to the recipient's public bundle (HPKE base mode), and
    /// anyone can sign with their OWN key — so "signed by someone" is not
    /// enough. Binding `conv` to the signer means a preview can only ever
    /// point at a thread with the identity that wrote it; a relay minting
    /// previews with its own key cannot name someone else's conversation, and
    /// the opener additionally checks that the signer is a known contact.
    public var isAuthentic: Bool {
        guard let signer = senderRoutingID else { return false }
        return verifySignature() && conv == signer
    }
}

public enum PushPreviewError: Error, Equatable {
    case malformed
    /// The preview opened but carries no valid sender signature — the sender
    /// did not write it (or it was altered in transit).
    case badSignature
}

public enum PushPreviewCodec {
    /// HPKE info separating previews from messages and call signaling.
    public static var info: Data { ChatCiphersuite.info("push") }

    /// Longest plaintext snippet carried in a push. Keeps the sealed preview
    /// far under APNs' 4 KB alert limit.
    public static let maxSnippet = 140
    /// Longest sender name carried.
    public static let maxTitle = 64

    /// Sign, seal, and encode a preview for `recipient`; returns the opaque
    /// string for `Envelope.push` (a `SealedBody.base64`). `keystore` is the
    /// SENDER's identity: it signs the content and seals to the recipient.
    public static func seal(_ preview: PushPreview, to recipient: IdentityPublicBundle, keystore: IdentityKeystore) throws -> String {
        var signed = preview
        signed.sender = keystore.publicBundle.base64
        signed.sig = try keystore.sign(signed.signingBytes())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(signed)
        return try keystore.seal(plaintext, to: recipient, info: info).base64
    }

    /// Open an `Envelope.push` string addressed to `keystore`'s identity.
    /// Throws `PushPreviewError.badSignature` when the sender's signature does
    /// not verify — an unsigned or forged preview is never returned.
    public static func open(_ push: String, keystore: IdentityKeystore) throws -> PushPreview {
        guard let sealed = SealedBody(base64: push) else {
            throw PushPreviewError.malformed
        }
        let plaintext = try keystore.open(sealed, info: info)
        let preview = try JSONDecoder().decode(PushPreview.self, from: plaintext)
        guard preview.isAuthentic else {
            throw PushPreviewError.badSignature
        }
        return preview
    }

    /// Build a preview for an outgoing message from its plain pieces.
    public static func make(id: String, sender: String, conv: String?, kind: PushPreview.Kind, text: String?) -> PushPreview {
        let noun: String
        switch kind {
        case .text, .call: noun = ""
        case .photo: noun = "Photo"
        case .file: noun = "File"
        }
        let text = snippet(text ?? "")
        return PushPreview(
            id: id,
            title: String(sender.prefix(maxTitle)),
            body: text.isEmpty ? noun : text,
            kind: kind,
            conv: conv
        )
    }

    /// One line, whitespace-collapsed, capped to `maxSnippet` characters.
    public static func snippet(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxSnippet else { return collapsed }
        return String(collapsed.prefix(maxSnippet - 1)) + "…"
    }
}
