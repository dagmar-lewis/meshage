import CryptoKit
import Foundation
import OSLog
import Security

/// Minimal ASN.1 DER writer + self-signed X.509 certificate builder.
///
/// The certificate's leaf key IS the identity signing key, so the SPKI SHA-256
/// a peer pins equals the contact-card fingerprint (PLAN §2, §4). Built by hand
/// because the standard iOS APIs don't expose cert creation from an existing key.
enum CertificateBuilder {

    enum CertError: Error {
        case encoding
        case signingFailed
        case identityLinkFailed(OSStatus)
        case keyNotPermanent
    }

    // MARK: DER primitives

    private static func length(_ n: Int) -> Data {
        if n < 0x80 {
            return Data([UInt8(n)])
        }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        }
        return Data([UInt8(0x80 | bytes.count)]) + Data(bytes)
    }

    private static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    private static func sequence(_ parts: [Data]) -> Data {
        tlv(0x30, parts.reduce(into: Data()) { $0.append($1) })
    }

    private static func set(_ parts: [Data]) -> Data {
        tlv(0x31, parts.reduce(into: Data()) { $0.append($1) })
    }

    private static func integer(_ value: Int) -> Data {
        tlv(0x02, Data([UInt8(value)]))
    }

    /// Positive big integer from arbitrary bytes (DER: minimal, high bit cleared).
    private static func bigPositiveInteger(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        if bytes.first.map({ $0 >= 0x80 }) == true {
            bytes.insert(0x00, at: 0)
        }
        while bytes.count > 1, bytes.first == 0, bytes.count > 1, bytes[1] < 0x80 {
            bytes.removeFirst()
        }
        return tlv(0x02, Data(bytes))
    }

    private static func oid(_ bytes: [UInt8]) -> Data {
        tlv(0x06, Data(bytes))
    }

    private static func utf8(_ s: String) -> Data {
        tlv(0x0C, Data(s.utf8))
    }

    private static func utcTime(_ date: Date) -> Data {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let s = String(format: "%02d%02d%02d%02d%02d%02dZ",
                       c.year! % 100, c.month!, c.day!, c.hour!, c.minute!, c.second!)
        return tlv(0x17, Data(s.utf8))
    }

    private static func bitString(_ data: Data, unusedBits: UInt8 = 0) -> Data {
        tlv(0x03, Data([unusedBits]) + data)
    }

    private static func octetString(_ data: Data) -> Data {
        tlv(0x04, data)
    }

    private static func boolean(_ value: Bool) -> Data {
        tlv(0x01, Data([value ? 0xFF : 0x00]))
    }

    /// [n] EXPLICIT context tag.
    private static func explicitContext(_ n: UInt8, _ content: Data) -> Data {
        tlv(0xA0 | n, content)
    }

    private static func null() -> Data {
        tlv(0x05, Data())
    }

    // MARK: OIDs

    private static let oidEcdsaWithSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
    private static let oidCommonName: [UInt8] = [0x55, 0x04, 0x03]
    private static let oidBasicConstraints: [UInt8] = [0x55, 0x1D, 0x13]
    private static let oidKeyUsage: [UInt8] = [0x55, 0x1D, 0x0F]
    private static let oidExtKeyUsage: [UInt8] = [0x55, 0x1D, 0x25]
    private static let oidServerAuth: [UInt8] = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]
    private static let oidClientAuth: [UInt8] = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02]

    // MARK: Building blocks

    private static func algorithmIdentifier() -> Data {
        sequence([oid(oidEcdsaWithSHA256), null()])
    }

    private static func name(cn: String) -> Data {
        let cnAttr = sequence([oid(oidCommonName), utf8(cn)])
        return sequence([set([cnAttr])])
    }

    /// SPKI DER from a SecKey (raw point from external representation).
    static func spkiDER(for publicKey: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let raw = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw CertError.encoding
        }
        var der = Data([
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
        ])
        der.append(raw.dropFirst()) // drop the 0x04 point prefix; header already includes it
        return der
    }

    /// SHA-1 of the raw public key — the keychain's identity link value.
    static func publicKeyHash(for publicKey: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        guard let raw = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            return nil
        }
        return Data(Insecure.SHA1.hash(data: raw))
    }

    // MARK: Certificate

    /// Build and sign a self-signed certificate whose key is `privateKey`.
    /// Returns the DER bytes.
    static func selfSignedCert(privateKey: SecKey, commonName: String) throws -> Data {
        let spki = try spkiDER(for: SecKeyCopyPublicKey(privateKey)!)
        let now = Date()
        let notAfter = now.addingTimeInterval(60 * 60 * 24 * 365 * 10)

        // serial: 16 random bytes, positive
        var serialBytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        serialBytes[0] &= 0x7F
        if serialBytes[0] == 0 { serialBytes[0] = 1 }

        // Extensions
        let basicConstraints = sequence([
            oid(oidBasicConstraints),
            octetString(sequence([boolean(true)])),
        ])
        // digitalSignature (bit 0) + keyAgreement (bit 4): 0x88, 3 unused bits.
        // The extension value is OCTET STRING-wrapped like every X.509 extension
        // — unwrapped, SecCertificateCreateWithData rejects the whole cert.
        let keyUsage = sequence([
            oid(oidKeyUsage),
            octetString(bitString(Data([0x88]), unusedBits: 3)),
        ])
        let extKeyUsage = sequence([
            oid(oidExtKeyUsage),
            octetString(sequence([oid(oidServerAuth), oid(oidClientAuth)])),
        ])
        let extensions = explicitContext(
            3,
            sequence([basicConstraints, keyUsage, extKeyUsage])
        )

        let issuer = name(cn: commonName)
        let tbs = sequence([
            explicitContext(0, integer(2)), // version v3
            bigPositiveInteger(Data(serialBytes)),
            algorithmIdentifier(),
            issuer,
            sequence([utcTime(now), utcTime(notAfter)]),
            issuer, // self-signed: subject == issuer
            spki,
            extensions,
        ])

        guard let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, nil) as Data? else {
            throw CertError.signingFailed
        }

        return sequence([tbs, algorithmIdentifier(), bitString(sig)])
    }

    // MARK: Identity creation (cert ↔ private key keychain link)

    /// Add the cert to the keychain and return the SecIdentity linking it to the
    /// private key. Requires the private key to be permanent in the keychain with
    /// `kSecAttrApplicationLabel` = SHA-1 of its public key.
    static func makeIdentity(certDER: Data, privateKey: SecKey) throws -> SecIdentity {
        guard let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw CertError.encoding
        }

        // Remove stale cert of the same label, then add fresh.
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: "meshage-identity-cert",
        ]
        SecItemDelete(certQuery as CFDictionary)
        var addQuery = certQuery
        addQuery[kSecValueData as String] = certDER
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw CertError.identityLinkFailed(status)
        }

        var result: AnyObject?
        let identityQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
        ]
        let linkStatus = SecItemCopyMatching(identityQuery as CFDictionary, &result)
        if linkStatus == errSecSuccess, let identity = result as! SecIdentity? {
            return identity
        }
        // The keychain won't synthesize the identity (some runtimes — notably
        // current simulators — never resolve kSecClassIdentity). Import a
        // hand-built PKCS#12 instead, which yields the identity directly.
        let p12 = try PKCS12Builder.build(certDER: certDER, privateKey: privateKey)
        var importResult: CFArray?
        let importStatus = SecPKCS12Import(p12 as CFData, [
            kSecImportExportPassphrase as String: "meshage",
        ] as CFDictionary, &importResult)
        guard importStatus == errSecSuccess,
              let items = importResult as? [[String: Any]],
              let identity = items.first?[kSecImportItemIdentity as String] as! SecIdentity? else {
            Logger(subsystem: "app.meshage", category: "identity").error("PKCS#12 import failed (status \(importStatus)) — no SecIdentity available")
            throw CertError.identityLinkFailed(importStatus)
        }
        return identity
    }
}
