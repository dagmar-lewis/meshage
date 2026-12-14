import Crypto
import Foundation

/// Source of a raw ECDH shared secret for `PairwiseSession`.
///
/// The app implements this with the Secure Enclave agreement key
/// (`SecureEnclave.P256.KeyAgreement.PrivateKey` → `SharedSecret`); MeshCore's
/// software keystore implements it with plain swift-crypto. Keeping the protocol
/// at the *shared-secret* level means the ratchet and message codec stay
/// portable while the enclave key never leaves secure hardware (PLAN §2, §6).
public protocol AgreementKeySource: Sendable {
    /// Raw shared secret bytes (32 bytes for P-256 ECDH) with the peer key.
    func sharedSecretBytes(with peer: P256.KeyAgreement.PublicKey) throws -> Data
}

public extension AgreementKeySource {
    /// Build a pairwise session with a contact. `context` is the direction
    /// label (sender routing ID) — see PairwiseSession.
    func makeSession(with peer: IdentityPublicBundle, context: String) throws -> PairwiseSession {
        guard let peerKey = peer.agreementKey else {
            throw MeshCoreError.cryptoFailure("peer agreement key malformed")
        }
        let secret = try sharedSecretBytes(with: peerKey)
        return PairwiseSession(sharedSecret: secret, context: context)
    }
}

/// Software implementation for tests, relays-side tooling, and simulator fallback.
/// `@unchecked`: the struct is immutable and P-256 keys are value-like, but
/// Linux swift-crypto does not mark the key type Sendable.
public struct SoftwareAgreementKey: AgreementKeySource, @unchecked Sendable {
    let privateKey: P256.KeyAgreement.PrivateKey

    public init(_ privateKey: P256.KeyAgreement.PrivateKey) {
        self.privateKey = privateKey
    }

    public func sharedSecretBytes(with peer: P256.KeyAgreement.PublicKey) throws -> Data {
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        return secret.withUnsafeBytes { Data($0) }
    }
}

/// Pairwise E2E session over a hash ratchet (PLAN §6: "start with sealed boxes +
/// hash ratchet, upgrade path to Double Ratchet").
///
/// - Root key: HKDF-SHA256(sharedSecret, info "session-root/<context>"). Callers
///   pass the *direction label* (e.g. the sender's routing ID) as `context`, so
///   both peers derive the same per-direction chains deterministically.
/// - Per direction: message key_n = HKDF(chain_n, "msg"),
///   chain_{n+1} = HKDF(chain_n, "chain") → forward secrecy as the chain advances.
/// - AEAD: AES-128-GCM, random 12-byte nonce prepended to ciphertext.
/// - Counters are kept by the caller (persisted per conversation); the session is
///   stateless across calls so it can be rebuilt from the persisted chain position.
public final class PairwiseSession: Sendable {
    private let rootKey: Data

    public init(sharedSecret: Data, context: String) {
        self.rootKey = Data(HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: Data("meshage".utf8),
            info: Data("session-root/\(context)".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) })
    }

    /// The chain position zero (first message key derives from this).
    public var initialChainKey: Data { rootKey }

    // MARK: Chain derivation (pure functions — state lives with the caller)

    /// Advance a chain key one step.
    public static func nextChainKey(_ chainKey: Data) -> Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: chainKey),
            salt: Data(),
            info: Data("chain".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    /// Message key for a given chain position.
    public static func messageKey(_ chainKey: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: chainKey),
            salt: Data(),
            info: Data("msg".utf8),
            outputByteCount: 16
        )
    }

    public static func initialChainKey(rootKey: Data) -> Data { rootKey }

    // MARK: Encrypt / decrypt

    /// Encrypt one message with the chain key at position `counter`.
    /// Returns the wire body (nonce ‖ ciphertext); does NOT advance chains.
    public func encrypt(_ plaintext: Data, chainKey: Data) throws -> Data {
        let key = Self.messageKey(chainKey)
        let nonce = Self.randomNonce()
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: .init(data: nonce))
        var out = nonce
        out.append(sealed.ciphertext + sealed.tag)
        return out
    }

    /// Decrypt a wire body produced by `encrypt` with the chain key at that message's position.
    public func decrypt(_ body: Data, chainKey: Data) throws -> Data {
        guard body.count > 28 else { // 12 nonce + 16 tag minimum
            throw MeshCoreError.cryptoFailure("session body too short")
        }
        let nonce = body.prefix(12)
        let rest = body.dropFirst(12)
        let tag = rest.suffix(16)
        let ct = rest.dropLast(16)
        let box = try AES.GCM.SealedBox(nonce: .init(data: nonce), ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: Self.messageKey(chainKey))
    }

    static func randomNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<12 { bytes[i] = UInt8.random(in: 0...255) }
        return Data(bytes)
    }
}

public extension PairwiseSession {
    /// Seal an `InnerPayload` as a message body for this session.
    func seal(payload: InnerPayload, chainKey: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(payload)
        return try encrypt(plaintext, chainKey: chainKey)
    }

    /// Open a message body into an `InnerPayload`.
    func openPayload(_ body: Data, chainKey: Data) throws -> InnerPayload {
        let plaintext = try decrypt(body, chainKey: chainKey)
        return try JSONDecoder().decode(InnerPayload.self, from: plaintext)
    }
}
