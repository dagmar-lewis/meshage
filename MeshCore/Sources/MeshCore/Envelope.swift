import Crypto
import Foundation

/// Protocol version for the wire envelope format. Bump on breaking changes.
public enum ChatProtocol {
    /// Current wire protocol version (`v` field on every envelope).
    public static let version: Int = 1

    /// Default direct-listener TCP port (also the Bonjour service port).
    public static let defaultPort: Int = 47474

    /// Bonjour service type advertised in `lan` mode.
    public static let bonjourService = "_chat._tcp"

    /// Chunk size for attachments on the wire (~256 KiB before base64).
    public static let chunkSize: Int = 256 * 1024

    /// Offers older than this are dropped and logged as missed calls — an
    /// offline peer waking late from a relay inbox must not ring a stale call.
    public static let staleCallSeconds: Int = 60
}

/// The envelope types on the wire (PLAN §5). One JSON envelope per WebSocket message.
public enum EnvelopeType: String, Codable, Sendable, CaseIterable {
    /// Connection handshake / registration (direct listener and relay).
    case hello
    /// End-to-end encrypted user message.
    case msg
    /// Transport-level delivery acknowledgement (direct transport only).
    case ack
    /// Read receipt payload (direct transport only — never relayed; over a relay
    /// read state rides inside an opaque encrypted `msg` body).
    case receipt
    /// Ephemeral typing indicator (direct transport only).
    case typing
    /// Pull queued envelopes from a relay inbox.
    case fetch
    /// Attachment chunk (opaque encrypted bytes + chunk metadata).
    case chunk
    /// Signed endpoint-update envelope (endpoint churn handling, PLAN §3).
    case endpoints
    /// E2E-encrypted call-signaling envelope (offer/answer/ICE/hangup, M6).
    /// Like `.msg` this is opaque ciphertext to relays, but it never touches
    /// the message hash ratchet or conversation sequence numbers.
    case call
}

/// One wire envelope. JSON UTF-8, binary fields base64.
///
/// Wire shape:
/// ```json
/// {"v":1,"type":"msg","id":"…","to":"b64","conv":"uuid","seq":12,"ts":1700000000000,
///  "sender":"b64","body":"b64","sig":"b64"}
/// ```
/// Relays see only: recipient fingerprint (`to`), message ID, size, timestamps.
/// `body` is opaque ciphertext; `sig` is over `signingBytes`.
public struct Envelope: Codable, Sendable, Equatable, Hashable {
    public var v: Int
    public var type: EnvelopeType
    /// UUID, used for dedupe and acks.
    public var id: String
    /// Recipient identity bundle (base64 of `IdentityPublicBundle` encoding), or null
    /// for control envelopes addressed to the transport itself.
    public var to: String?
    /// Conversation ID (UUID string), or null for control envelopes.
    public var conv: String?
    /// Per-conversation per-sender sequence number (ordering + gap detection).
    public var seq: Int?
    /// Sender timestamp, milliseconds since epoch.
    public var ts: Int?
    /// Sender identity bundle (base64).
    public var sender: String?
    /// E2E ciphertext or control payload (base64). Opaque to relays.
    public var body: Data?
    /// ECDSA-P256 signature over `signingBytes` by the sender key (base64 DER).
    public var sig: Data?

    public init(
        v: Int = ChatProtocol.version,
        type: EnvelopeType,
        id: String = UUID().uuidString,
        to: String? = nil,
        conv: String? = nil,
        seq: Int? = nil,
        ts: Int? = nil,
        sender: String? = nil,
        body: Data? = nil,
        sig: Data? = nil
    ) {
        self.v = v
        self.type = type
        self.id = id
        self.to = to
        self.conv = conv
        self.seq = seq
        self.ts = ts
        self.sender = sender
        self.body = body
        self.sig = sig
    }

    // MARK: Codec

    /// Encode to one JSON UTF-8 message for the wire.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Decode one JSON UTF-8 wire message.
    public static func decode(_ data: Data) throws -> Envelope {
        let decoded = try JSONDecoder().decode(Envelope.self, from: data)
        guard decoded.v == ChatProtocol.version else {
            throw MeshCoreError.protocolVersionMismatch(got: decoded.v, want: ChatProtocol.version)
        }
        return decoded
    }

    // MARK: Signing

    /// Deterministic, length-prefixed byte serialization of every signed field,
    /// in fixed order. The `sig` field itself is excluded (it covers this payload).
    public func signingBytes() throws -> Data {
        var out = Data()
        func field(_ s: String) throws {
            let bytes = Data(s.utf8)
            out.append(UInt32(bytes.count).bigEndianBytes)
            out.append(bytes)
        }
        try field(String(v))
        try field(type.rawValue)
        try field(id)
        try field(to ?? "")
        try field(conv ?? "")
        try field(String(seq ?? 0))
        try field(String(ts ?? 0))
        try field(sender ?? "")
        out.append(UInt32(body?.count ?? 0).bigEndianBytes)
        out.append(body ?? Data())
        return out
    }

    /// Sign this envelope in place with the given keystore.
    public mutating func sign(with keystore: some IdentityKeystore) throws {
        guard sig == nil else { throw MeshCoreError.alreadySigned }
        sig = try keystore.sign(try signingBytes())
    }

    /// Verify the envelope signature against the sender identity bundle in `sender`.
    /// Returns false if `sender`/`sig` are missing, malformed, or the signature fails.
    public func verifySignature() -> Bool {
        guard let senderB64 = sender,
              let bundle = IdentityPublicBundle(base64: senderB64),
              let sig else { return false }
        return bundle.verify(signature: sig, over: (try? signingBytes()) ?? Data())
    }

    /// Base64 sender bundle decoded, if present and well-formed.
    public var senderBundle: IdentityPublicBundle? {
        sender.flatMap { IdentityPublicBundle(base64: $0) }
    }
}

public extension FixedWidthInteger {
    /// Big-endian byte representation, appended-friendly.
    var bigEndianBytes: Data {
        withUnsafeBytes(of: bigEndian) { Data($0) }
    }
}
