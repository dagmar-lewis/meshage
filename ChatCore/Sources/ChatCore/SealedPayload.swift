import Foundation

/// Everything that travels inside an encrypted message body. Relays never see
/// any of this — `Envelope.body` is `SealedBody.base64` of a sealed `InnerPayload`.
public struct InnerPayload: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case text
        case attachmentMeta = "attachment-meta"
        case receipt
        case endpointUpdate = "endpoint-update"
    }

    /// What kind of payload this is.
    public var kind: Kind
    /// Plaintext for `.text`.
    public var text: String?
    /// Attachment metadata for `.attachmentMeta`.
    public var attachment: AttachmentMeta?
    /// Receipt payload for `.receipt`.
    public var receipt: ReceiptPayload?
    /// Fresh endpoints for `.endpointUpdate` (endpoint churn, PLAN §3).
    public var endpoints: [Endpoint]?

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

    public init(blobID: String, name: String, mimeType: String, size: Int, sha256: String) {
        self.blobID = blobID
        self.name = name
        self.mimeType = mimeType
        self.size = size
        self.sha256 = sha256
    }
}

/// Read receipt: which message and which state. Only sent direct (transport `receipt`)
/// or sealed inside a `msg` when a relay is in the path.
public struct ReceiptPayload: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case delivered
        case read
    }

    public var messageID: String
    public var state: State

    public init(messageID: String, state: State) {
        self.messageID = messageID
        self.state = state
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
