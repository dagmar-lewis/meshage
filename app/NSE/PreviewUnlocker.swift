import Crypto
import Foundation
import MeshCore
import Security

/// Opens the sealed notification preview a push carries (PLAN-v5 §6.4 /
/// decision D2) so the Notification Service Extension can show who wrote and
/// a snippet without waking the app, the message database, or the ratchet.
/// The push gateway and APNs only ever saw opaque bytes.
enum PreviewUnlocker {
    enum Failure: Error {
        case malformed
        case unsupportedKey
    }

    /// `sealed` is `Envelope.push`: a `SealedBody.base64` HPKE-sealed to the
    /// identity's agreement key under `PushPreviewCodec.info`. The preview
    /// must be self-consistent (signed by the identity its `conv` names) and
    /// that signer must be a known contact — an encrypted-but-unauthenticated
    /// preview could be minted by anyone holding the recipient's public card,
    /// the relay included.
    static func open(_ sealed: String, material: PreviewKeyMaterial, allowedSenders: Set<String>) -> PushPreview? {
        guard let body = SealedBody(base64: sealed) else { return nil }
        do {
            let keys = try keyPair(for: material)
            let plaintext = try HPKEOpen.open(
                enc: body.enc,
                ciphertext: body.ct,
                info: PushPreviewCodec.info,
                recipientPublicKey: keys.publicKey,
                sharedSecret: { epk in
                    try keys.sharedSecretBytes(epk)
                }
            )
            let preview = try JSONDecoder().decode(PushPreview.self, from: plaintext)
            guard preview.isAuthentic, let sender = preview.senderRoutingID, allowedSenders.contains(sender) else {
                return nil
            }
            return preview
        } catch {
            return nil
        }
    }

    /// The agreement key restored from its persisted representation.
    private struct KeyPair {
        var publicKey: Data
        var sharedSecretBytes: (P256.KeyAgreement.PublicKey) throws -> Data
    }

    private static func keyPair(for material: PreviewKeyMaterial) throws -> KeyPair {
        #if targetEnvironment(simulator)
        // Simulator identities are always software keys; an SE blob cannot
        // exist there.
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: material.data)
        return KeyPair(publicKey: key.publicKey.x963Representation) { epk in
            try rawSecret(key.sharedSecretFromKeyAgreement(with: epk))
        }
        #else
        if material.secureEnclave {
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: material.data)
            return KeyPair(publicKey: key.publicKey.x963Representation) { epk in
                try rawSecret(key.sharedSecretFromKeyAgreement(with: epk))
            }
        }
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: material.data)
        return KeyPair(publicKey: key.publicKey.x963Representation) { epk in
            try rawSecret(key.sharedSecretFromKeyAgreement(with: epk))
        }
        #endif
    }

    private static func rawSecret(_ secret: SharedSecret) -> Data {
        secret.withUnsafeBytes { Data($0) }
    }
}
