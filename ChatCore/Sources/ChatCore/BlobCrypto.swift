import Crypto
import Foundation

/// Attachment blob encryption (PLAN §5/§7): blobs at rest on a relay are
/// client-encrypted with a per-blob key derived from the pairwise shared
/// secret — `HKDF(secret, info "blob/<blobID>")` — so the blobID alone never
/// decrypts anything and relays store only ciphertext.
public enum BlobCrypto {
    /// Deterministic per-blob AES-256 key. Both peers derive the same key from
    /// their pairwise shared secret and the blob ID announced in the metadata.
    public static func key(sharedSecret: Data, blobID: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: Data("p2pchat".utf8),
            info: Data("blob/\(blobID)".utf8),
            outputByteCount: 32
        )
    }

    /// Encrypt blob bytes: random 12-byte nonce ‖ ciphertext ‖ tag.
    public static func encrypt(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        let nonce = PairwiseSession.randomNonce()
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: .init(data: nonce))
        var out = nonce
        out.append(sealed.ciphertext + sealed.tag)
        return out
    }

    /// Decrypt a body produced by `encrypt`.
    public static func decrypt(_ body: Data, key: SymmetricKey) throws -> Data {
        guard body.count > 28 else {
            throw ChatCoreError.cryptoFailure("blob body too short")
        }
        let nonce = body.prefix(12)
        let rest = body.dropFirst(12)
        let tag = rest.suffix(16)
        let ciphertext = rest.dropLast(16)
        let box = try AES.GCM.SealedBox(nonce: .init(data: nonce), ciphertext: ciphertext, tag: tag)
        return try AES.GCM.open(box, using: key)
    }
}

public extension AgreementKeySource {
    /// Per-blob key for this peer pair (senders and receivers agree on blobID).
    func blobKey(with peer: IdentityPublicBundle, blobID: String) throws -> SymmetricKey {
        guard let peerKey = peer.agreementKey else {
            throw ChatCoreError.cryptoFailure("peer agreement key malformed")
        }
        let secret = try sharedSecretBytes(with: peerKey)
        return BlobCrypto.key(sharedSecret: secret, blobID: blobID)
    }
}
