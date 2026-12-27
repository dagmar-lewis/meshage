import MeshCore
import CryptoKit
import Foundation
import Security

/// Keystore pieces built on SecKey (Security.framework) for signing/TLS and
/// CryptoKit for ECDH — see IdentityManager for the split rationale.
enum KeyMaterial {

    // MARK: Signing key (SecKey; enclave-backed when available)

    /// Generate the identity signing key. Enclave-backed on device; plain
    /// permanent key otherwise (Simulator). The keychain sets its application
    /// label to the SHA-1 of the public key, which is what links it into a
    /// SecIdentity with our certificate.
    static func generateSigningKey(secureEnclave: Bool) throws -> SecKey {
        var attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: "app.meshage.key.signing",
        ]
        if secureEnclave {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                .privateKeyUsage,
                &error
            ) else { throw MeshCoreError.cryptoFailure("access control creation failed") }
            attrs[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
            attrs[kSecAttrAccessControl as String] = access
            guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
                throw MeshCoreError.cryptoFailure("signing key generation failed")
            }
            return key
        }

        // Software key: generate ephemeral first, then add permanently with an
        // EXPLICIT ApplicationLabel. The system default is SHA-1 over the raw
        // point; the keychain links certificates by SHA-1 over the cert's SPKI —
        // with the default label the two never match and no SecIdentity is ever
        // linkable (the listener would silently start with no certificate).
        var error: Unmanaged<CFError>?
        var genAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: false,
        ]
        guard let key = SecKeyCreateRandomKey(genAttrs as CFDictionary, &error) else {
            throw MeshCoreError.cryptoFailure("signing key generation failed")
        }
        guard let publicKey = SecKeyCopyPublicKey(key),
              let spki = try? CertificateBuilder.spkiDER(for: publicKey) else {
            throw MeshCoreError.cryptoFailure("signing public key export failed")
        }
        let label = Data(Insecure.SHA1.hash(data: spki))
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: "app.meshage.key.signing",
        ] as CFDictionary)
        let addAttrs: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: "app.meshage.key.signing",
            kSecAttrApplicationLabel as String: label,
            kSecAttrIsPermanent as String: true, // without this, only a reference is stored — no private bytes
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueRef as String: key,
        ]
        let status = SecItemAdd(addAttrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw MeshCoreError.cryptoFailure("signing key persistence failed (\(status))")
        }
        return key
    }

    /// Restore the permanent signing key from the keychain (tag query).
    static func loadSigningKey() -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: "app.meshage.key.signing",
            kSecReturnRef as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let cfResult = result else { return nil }
        return cfResult as! SecKey
    }

    static func sign(_ data: Data, with key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            key, .ecdsaSignatureMessageX962SHA256, data as CFData, &error
        ) as Data? else {
            throw MeshCoreError.cryptoFailure("signing failed")
        }
        return sig
    }

    static func publicBundle(signingKey: SecKey, agreementKey: P256.KeyAgreement.PublicKey) throws -> IdentityPublicBundle {
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(signingKey),
              let signingRaw = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw MeshCoreError.cryptoFailure("signing public key export failed")
        }
        let signingPub = try P256.Signing.PublicKey(x963Representation: signingRaw)
        return IdentityPublicBundle(signing: signingPub, agreement: agreementKey)
    }

    // MARK: Agreement key (CryptoKit; ECDH for PairwiseSession)

    struct GeneratedAgreement {
        let source: AgreementKeySource
        let publicKey: P256.KeyAgreement.PublicKey
        /// Persist blob (enclave dataRepresentation or software rawRepresentation).
        let persist: Data
    }

    static func generateAgreementKey(secureEnclave: Bool) throws -> GeneratedAgreement {
        if secureEnclave, SecureEnclave.isAvailable {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                .privateKeyUsage,
                &error
            ) else { throw MeshCoreError.cryptoFailure("access control creation failed") }
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
            return GeneratedAgreement(
                source: SecureEnclaveAgreementKey(privateKey: key),
                publicKey: key.publicKey,
                persist: key.dataRepresentation
            )
        }
        let key = P256.KeyAgreement.PrivateKey()
        return GeneratedAgreement(
            source: SoftwareAgreementKey(key),
            publicKey: key.publicKey,
            persist: key.rawRepresentation
        )
    }

    static func restoreAgreementKey(secureEnclave: Bool, data: Data) throws -> GeneratedAgreement {
        if secureEnclave {
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: data)
            return GeneratedAgreement(
                source: SecureEnclaveAgreementKey(privateKey: key),
                publicKey: key.publicKey,
                persist: data
            )
        }
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: data)
        return GeneratedAgreement(
            source: SoftwareAgreementKey(key),
            publicKey: key.publicKey,
            persist: data
        )
    }
}

/// `AgreementKeySource` backed by the enclave agreement key.
struct SecureEnclaveAgreementKey: AgreementKeySource {
    let privateKey: SecureEnclave.P256.KeyAgreement.PrivateKey

    func sharedSecretBytes(with peer: P256.KeyAgreement.PublicKey) throws -> Data {
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        return secret.withUnsafeBytes { Data($0) }
    }
}

/// `IdentityKeystore` facade over the SecKey signing key — used by
/// `Envelope.sign(with:)`. Message bodies never touch HPKE here; they ride
/// `PairwiseSession` (PLAN §6).
struct SecKeyKeystore: IdentityKeystore {
    let signingKey: SecKey
    let publicBundle: IdentityPublicBundle
    /// ECDH source for HPKE open (call signaling). CryptoKit's HPKE.Recipient
    /// cannot wrap a Secure Enclave key, so open goes through `HPKEOpen`
    /// with this source's ECDH primitive (works for software and SE keys).
    var agreementSource: AgreementKeySource?

    func sign(_ data: Data) throws -> Data {
        try KeyMaterial.sign(data, with: signingKey)
    }

    func seal(_ plaintext: Data, to recipient: IdentityPublicBundle, info: Data) throws -> SealedBody {
        guard let peerKey = recipient.agreementKey else {
            throw MeshCoreError.cryptoFailure("recipient agreement key malformed")
        }
        var sender = try HPKE.Sender(
            recipientKey: peerKey,
            ciphersuite: HPKE.Ciphersuite(kem: .P256_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_128),
            info: info
        )
        let ct = try sender.seal(plaintext)
        return SealedBody(enc: sender.encapsulatedKey, ct: ct)
    }

    func open(_ body: SealedBody, info: Data) throws -> Data {
        guard let agreementSource else {
            throw MeshCoreError.cryptoFailure("no agreement key for HPKE open")
        }
        return try HPKEOpen.open(
            enc: body.enc,
            ciphertext: body.ct,
            info: info,
            recipientPublicKey: publicBundle.agreement,
            sharedSecret: { try agreementSource.sharedSecretBytes(with: $0) }
        )
    }
}
