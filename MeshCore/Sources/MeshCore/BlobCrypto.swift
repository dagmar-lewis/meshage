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
            salt: Data("meshage".utf8),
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
            throw MeshCoreError.cryptoFailure("blob body too short")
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
    /// Legacy path: the key derives from the *static* pairwise secret, so it
    /// has no forward secrecy. New attachments carry a random content key
    /// inside the sealed message instead (`AttachmentMeta.key`).
    func blobKey(with peer: IdentityPublicBundle, blobID: String) throws -> SymmetricKey {
        guard let peerKey = peer.agreementKey else {
            throw MeshCoreError.cryptoFailure("peer agreement key malformed")
        }
        let secret = try sharedSecretBytes(with: peerKey)
        return BlobCrypto.key(sharedSecret: secret, blobID: blobID)
    }
}

public extension BlobCrypto {
    /// A fresh random AES-256 content key for one attachment.
    static func randomContentKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    /// Decode a content key from its base64 wire form (`AttachmentMeta.key`).
    static func contentKey(base64: String) -> SymmetricKey? {
        guard let data = Data(base64Encoded: base64), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    /// Base64 wire form of a content key.
    static func base64(_ key: SymmetricKey) -> String {
        key.withUnsafeBytes { Data($0) }.base64EncodedString()
    }
}
