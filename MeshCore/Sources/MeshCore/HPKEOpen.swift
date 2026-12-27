import Crypto
import Foundation

/// Base-mode HPKE open for the ciphersuite MeshCore uses everywhere:
/// DHKEM(P-256, HKDF-SHA256) + HKDF-SHA256 + AES-128-GCM (RFC 9180).
///
/// Why not CryptoKit's `HPKE.Recipient`: it only accepts a software
/// `P256.KeyAgreement.PrivateKey`. The app's identity agreement key lives in
/// the Secure Enclave on device (non-exportable), so opening must go through
/// `AgreementKeySource.sharedSecretBytes(with:)` (the ECDH step) instead.
/// This implements the RFC's DHKEM Decap + base-mode key schedule + AEAD open
/// on top of that single primitive (which also covers software keys).
public enum HPKEOpen {
    private static let versionLabel = Data("HPKE-v1".utf8)

    // Identifiers for the fixed ciphersuite.
    private static let kemId: UInt16 = 0x0010 // DHKEM(P-256, HKDF-SHA256)
    private static let kdfId: UInt16 = 0x0001 // HKDF-SHA256
    private static let aeadId: UInt16 = 0x0001 // AES-128-GCM

    /// Open one base-mode HPKE ciphertext.
    /// - Parameters:
    ///   - body: `SealedBody` fields (`enc` = KEM encapsulated key, `ct` =
    ///     AEAD ciphertext‖tag).
    ///   - info: the HPKE `info` context the sender sealed with.
    ///   - recipientPublicKey: the recipient's own agreement public key
    ///     (X9.63 uncompressed point, 65 bytes) — part of the KEM context.
    ///   - sharedSecret: ECDH(recipient private agreement key, peer
    ///     ephemeral public key) — 32 bytes.
    public static func open(
        enc: Data,
        ciphertext: Data,
        info: Data,
        recipientPublicKey: Data,
        sharedSecret: (P256.KeyAgreement.PublicKey) throws -> Data
    ) throws -> Data {
        guard let epk = try? P256.KeyAgreement.PublicKey(x963Representation: enc) else {
            throw MeshCoreError.cryptoFailure("HPKE enc is not a valid P-256 point")
        }

        let dh = try sharedSecret(epk)

        // DHKEM.Decap: shared_secret = ExtractAndExpand(dh, enc || pkRm)
        let kemSuite = suiteId(prefix: "KEM", kemId)
        let eaePrk = labeledExtract(salt: Data(), label: "eae_prk", ikm: dh, suiteId: kemSuite)
        var kemContext = Data()
        kemContext.append(enc)
        kemContext.append(recipientPublicKey)
        let kemSecret = labeledExpand(prk: eaePrk, label: "shared_secret", info: kemContext, length: 32, suiteId: kemSuite)

        // KeySchedule(mode=base): psk = "", psk_id = ""
        let ksSuite = suiteId(prefix: "HPKE", kemId, kdfId, aeadId)
        let pskIdHash = labeledExtract(salt: Data(), label: "psk_id_hash", ikm: Data(), suiteId: ksSuite)
        let infoHash = labeledExtract(salt: Data(), label: "info_hash", ikm: info, suiteId: ksSuite)
        var ksContext = Data([0x00]) // mode_base
        ksContext.append(pskIdHash)
        ksContext.append(infoHash)

        let secret = labeledExtract(salt: kemSecret, label: "secret", ikm: Data(), suiteId: ksSuite)
        let key = labeledExpand(prk: secret, label: "key", info: ksContext, length: 16, suiteId: ksSuite)
        let baseNonce = labeledExpand(prk: secret, label: "base_nonce", info: ksContext, length: 12, suiteId: ksSuite)

        // AEAD.Open with seq 0 → nonce = base_nonce.
        guard ciphertext.count >= 16 else {
            throw MeshCoreError.cryptoFailure("HPKE ciphertext too short")
        }
        let tag = ciphertext.suffix(16)
        let ct = ciphertext.dropLast(16)
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: baseNonce),
            ciphertext: ct,
            tag: tag
        )
        return try AES.GCM.open(box, using: SymmetricKey(data: key))
    }

    // MARK: RFC 9180 primitives

    private static func suiteId(prefix: String, _ ids: UInt16...) -> Data {
        var out = Data(prefix.utf8)
        for id in ids {
            out.append(UInt8(id >> 8))
            out.append(UInt8(id & 0xff))
        }
        return out
    }

    private static func i2osp2(_ value: Int) -> Data {
        Data([UInt8((value >> 8) & 0xff), UInt8(value & 0xff)])
    }

    private static func labeledExtract(salt: Data, label: String, ikm: Data, suiteId: Data) -> Data {
        var labeledIkm = versionLabel
        labeledIkm.append(suiteId)
        labeledIkm.append(Data(label.utf8))
        labeledIkm.append(ikm)
        let prk = HKDF<SHA256>.extract(
            inputKeyMaterial: SymmetricKey(data: labeledIkm),
            salt: salt.isEmpty ? nil : salt
        )
        return Data(prk.withUnsafeBytes { Data($0) })
    }

    private static func labeledExpand(prk: Data, label: String, info: Data, length: Int, suiteId: Data) -> Data {
        var labeledInfo = i2osp2(length)
        labeledInfo.append(versionLabel)
        labeledInfo.append(suiteId)
        labeledInfo.append(Data(label.utf8))
        labeledInfo.append(info)
        let expanded = HKDF<SHA256>.expand(
            pseudoRandomKey: SymmetricKey(data: prk),
            info: labeledInfo,
            outputByteCount: length
        )
        return Data(expanded.withUnsafeBytes { Data($0) })
    }
}
