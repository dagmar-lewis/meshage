import Crypto
import Foundation

/// The public half of an identity: a P-256 signing key and a P-256 key-agreement
/// key, serialized as one canonical blob.
///
/// The signing key pairs into a self-signed TLS certificate, so TLS possession
/// proves identity (PLAN §2). The agreement key receives HPKE-sealed message bodies.
/// `fingerprint` = SHA-256 over the signing key's SPKI DER — the same value both
/// peers pin for TLS, so one number names the identity on cards, UI and wire.
public struct IdentityPublicBundle: Codable, Sendable, Equatable, Hashable {
    /// Raw X9.63 point encoding (65 bytes) of the signing public key.
    public var signing: Data
    /// Raw X9.63 point encoding (65 bytes) of the key-agreement public key.
    public var agreement: Data

    enum CodingKeys: String, CodingKey {
        case signing = "s"
        case agreement = "a"
    }

    public init(signing: Data, agreement: Data) {
        self.signing = signing
        self.agreement = agreement
    }

    public init(signing: P256.Signing.PublicKey, agreement: P256.KeyAgreement.PublicKey) {
        self.signing = signing.x963Representation
        self.agreement = agreement.x963Representation
    }

    // MARK: Wire encoding (base64 of canonical JSON)

    public var base64: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "" }
        return data.base64EncodedString()
    }

    public init?(base64: String) {
        guard let data = Data(base64Encoded: base64) else { return nil }
        self.init(data: data)
    }

    public init?(data: Data) {
        guard let decoded = try? JSONDecoder().decode(IdentityPublicBundle.self, from: data),
              // Reject structurally-valid JSON whose key bytes are not valid
              // P-256 points — malformed bundles must fail decode, not surface
              // as nil fingerprints downstream.
              decoded.signingKey != nil,
              decoded.agreementKey != nil else {
            return nil
        }
        self = decoded
    }

    // MARK: Keys

    public var signingKey: P256.Signing.PublicKey? {
        try? P256.Signing.PublicKey(x963Representation: signing)
    }

    public var agreementKey: P256.KeyAgreement.PublicKey? {
        try? P256.KeyAgreement.PublicKey(x963Representation: agreement)
    }

    /// SHA-256 over the signing key's SPKI DER — the TLS pin value.
    public var fingerprint: Data? {
        guard let signingKey else { return nil }
        return Fingerprint.spkiSHA256(of: signingKey)
    }

    /// Short human-comparable fingerprint, e.g. `"9F3A 21C4 …"` grouped hex.
    public var displayFingerprint: String {
        Fingerprint.displayFormat(fingerprint ?? Data())
    }

    /// Verify an ECDSA-P256 (DER) signature over `data` made by this identity's signing key.
    public func verify(signature der: Data, over data: Data) -> Bool {
        guard let key = signingKey,
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: der) else { return false }
        return (try? key.isValidSignature(sig, for: data)) ?? false
    }

    /// Verify an envelope whose `sender` field carries this bundle's base64.
    public func verify(_ envelope: Envelope) -> Bool {
        envelope.verifySignature()
    }
}

/// Anything that can sign on behalf of an identity and seal/open message bodies.
///
/// Two implementations:
/// - `SoftwareIdentityKeystore` — plain swift-crypto P-256 keys. Runs everywhere
///   (Linux relay, tests, iOS Simulator). Used by the app only as a fallback when
///   the Secure Enclave is unavailable (Simulator) — device builds use the enclave.
/// - The app's `SecureEnclaveKeystore` (CryptoKit `SecureEnclave.P256`) — keys are
///   non-exportable, so losing the device is losing the identity (PLAN risk #4).
public protocol IdentityKeystore: Sendable {
    var publicBundle: IdentityPublicBundle { get }
    /// ECDSA-P256 signature (DER) over `data`.
    func sign(_ data: Data) throws -> Data
    /// HPKE-seal `plaintext` to `recipient` (base mode; sender auth rides on `sig`).
    func seal(_ plaintext: Data, to recipient: IdentityPublicBundle, info: Data) throws -> SealedBody
    /// Open an HPKE-sealed body addressed to this identity.
    func open(_ body: SealedBody, info: Data) throws -> Data
}

/// HPKE output: encapsulated key + ciphertext, ready for base64 on the wire.
public struct SealedBody: Codable, Sendable, Equatable, Hashable {
    public var enc: Data
    public var ct: Data

    public init(enc: Data, ct: Data) {
        self.enc = enc
        self.ct = ct
    }

    public var base64: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "" }
        return data.base64EncodedString()
    }

    public init?(base64: String) {
        guard let data = Data(base64Encoded: base64),
              let decoded = try? JSONDecoder().decode(SealedBody.self, from: data) else { return nil }
        self = decoded
    }
}

/// Default HPKE ciphersuite: DHKEM(P-256, HKDF-SHA256) + HKDF-SHA256 + AES-128-GCM.
/// Standard, mass-market algorithms only (App Store export compliance, PLAN §14).
enum ChatCiphersuite {
    /// Computed (not stored) — HPKE.Ciphersuite is not Sendable on Linux, and a
    /// computed property avoids the global-state concurrency restriction.
    static var value: HPKE.Ciphersuite {
        HPKE.Ciphersuite(kem: .P256_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_128)
    }

    /// Context separation: "meshage/<version>/<purpose>".
    static func info(_ purpose: String) -> Data {
        Data("meshage/\(ChatProtocol.version)/\(purpose)".utf8)
    }
}

/// Software (exportable) identity — swift-crypto P-256. Used on Linux, in tests,
/// and on iOS Simulator where the Secure Enclave does not exist.
public final class SoftwareIdentityKeystore: IdentityKeystore, @unchecked Sendable {
    public let publicBundle: IdentityPublicBundle
    private let signingKey: P256.Signing.PrivateKey
    private let agreementKey: P256.KeyAgreement.PrivateKey

    public init() {
        let s = P256.Signing.PrivateKey()
        let a = P256.KeyAgreement.PrivateKey()
        signingKey = s
        agreementKey = a
        publicBundle = IdentityPublicBundle(signing: s.publicKey, agreement: a.publicKey)
    }

    public init(signing: P256.Signing.PrivateKey, agreement: P256.KeyAgreement.PrivateKey) {
        self.signingKey = signing
        self.agreementKey = agreement
        self.publicBundle = IdentityPublicBundle(signing: signing.publicKey, agreement: agreement.publicKey)
    }

    /// Raw P-256 private key bytes for software-key persistence (the relay's
    /// `relay-identity.json`). Never used for Secure Enclave identities.
    public var signingKeyRawRepresentation: Data { signingKey.rawRepresentation }
    public var agreementKeyRawRepresentation: Data { agreementKey.rawRepresentation }

    public func sign(_ data: Data) throws -> Data {
        try signingKey.signature(for: data).derRepresentation
    }

    public func seal(_ plaintext: Data, to recipient: IdentityPublicBundle, info: Data) throws -> SealedBody {
        guard let recipientKey = recipient.agreementKey else {
            throw MeshCoreError.cryptoFailure("recipient agreement key malformed")
        }
        var sender = try HPKE.Sender(
            recipientKey: recipientKey,
            ciphersuite: ChatCiphersuite.value,
            info: info
        )
        let ciphertext = try sender.seal(plaintext)
        return SealedBody(enc: sender.encapsulatedKey, ct: ciphertext)
    }

    public func open(_ body: SealedBody, info: Data) throws -> Data {
        var recipient = try HPKE.Recipient(
            privateKey: agreementKey,
            ciphersuite: ChatCiphersuite.value,
            info: info,
            encapsulatedKey: body.enc
        )
        return try recipient.open(body.ct)
    }
}
