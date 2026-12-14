import CryptoKit
import CommonCrypto
import Foundation
import Security

/// Minimal in-memory PKCS#12 builder — the only reliable way to obtain a
/// SecIdentity from a cert + software key pair on iOS (the keychain's
/// kSecClassIdentity synthesis doesn't resolve on current simulator runtimes,
/// and SecItemExport is macOS-only).
///
/// Emits an unencrypted PKCS#12 (RFC 7292): Data-wrapped SafeContents with a
/// certBag + keyBag linked by localKeyID, protected by an HMAC-SHA1 MacData
/// (the PKCS#12 KDF from Appendix B). SecPKCS12Import accepts this shape.
enum PKCS12Builder {

    enum P12Error: Error {
        case keyExportFailed
    }

    /// OID pieces (DER-encoded content, without tag/length).
    private static let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]          // 1.2.840.113549.1.7.1
    private static let oidKeyBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x01] // 1.2.840.113549.1.12.10.1.1
    private static let oidCertBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03] // ...10.1.3
    private static let oidShroudedKeyBag: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x02] // ...10.1.2
    private static let oidPBES2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]        // 1.2.840.113549.1.5.13
    private static let oidPBKDF2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]       // 1.2.840.113549.1.5.12
    private static let oidHMACWithSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]     // 1.2.840.113549.2.9
    private static let oidAES256CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 04, 0x01, 0x2A]      // 2.16.840.1.101.3.4.1.42
    private static let oidX509CertType: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01]  // 1.2.840.113549.1.9.22.1
    private static let oidLocalKeyID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x15]    // 1.2.840.113549.1.9.21
    private static let oidSHA1: [UInt8] = [0x2B, 0x0E, 0x03, 0x02, 0x1A]                                  // 1.3.14.3.2.26 (LibreSSL's MAC digest identifier)

    // MARK: Entry point

    /// Build a PKCS#12 blob holding the certificate and the PKCS#8 form of the key.
    static func build(certDER: Data, privateKey: SecKey) throws -> Data {
        let keyInfo = try pkcs8PrivateKeyInfo(privateKey)
        let localKeyID = Data(Insecure.SHA1.hash(data: certDER))

        // SafeBags: shrouded key + cert, linked by the shared localKeyID attribute.
        // Apple's importer only materializes an identity from a SHROUDED key bag
        // (a plain keyBag yields a cert-only import) and no longer accepts the
        // legacy PKCS12 PBES1 schemes — PBES2/PBKDF2-HMAC-SHA256/AES-256-CBC
        // (RFC 8018, the modern OpenSSL default) is what it decrypts.
        let encSalt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let encIV = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        var encKey = Data(count: 32)
        encKey.withUnsafeMutableBytes { keyPtr in
            encSalt.withUnsafeBytes { saltPtr in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    "meshage", "meshage".count,
                    saltPtr.baseAddress, encSalt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    2048,
                    keyPtr.baseAddress, 32
                )
            }
        }
        let shrouded = aes256CBC(encript: true, key: encKey, iv: encIV, data: keyInfo)
        let keyBag = sequence([
            oid(oidShroudedKeyBag),
            explicitContext(0, sequence([
                // EncryptedPrivateKeyInfo = SEQ { AlgorithmIdentifier, OCTET STRING ct }
                sequence([
                    oid(oidPBES2),
                    sequence([
                        sequence([
                            oid(oidPBKDF2),
                            sequence([
                                octetString(encSalt),
                                bigPositiveInteger(2048),
                                bigPositiveInteger(32),
                                sequence([oid(oidHMACWithSHA256), null()]),
                            ]),
                        ]),
                        sequence([oid(oidAES256CBC), octetString(encIV)]),
                    ]),
                ]),
                octetString(shrouded),
            ])),
            attributes([localKeyIDAttribute(localKeyID)]),
        ])
        let certBag = sequence([
            oid(oidCertBag),
            explicitContext(0, sequence([
                oid(oidX509CertType),
                explicitContext(0, octetString(certDER)),
            ])),
            attributes([localKeyIDAttribute(localKeyID)]),
        ])
        let safeContents = sequence([keyBag, certBag])

        // AuthenticatedSafe: one plaintext Data ContentInfo around SafeContents.
        let innerInfo = contentInfo(oidData, content: octetString(safeContents))
        let authSafeData = sequence([innerInfo])
        let authSafe = contentInfo(oidData, content: octetString(authSafeData))

        let salt = (0..<8).map { _ in UInt8.random(in: 0...255) }
        let mac = macData(authSafeData: authSafeData, salt: Data(salt), iterations: 1024)

        return sequence([integer(3), authSafe, mac])
    }

    // MARK: PKCS#8 from an iOS software EC key

    /// iOS `SecKeyCopyExternalRepresentation` for a P-256 private key is either
    /// `0x04 || X || Y || scalar` (97 bytes) or just the scalar (32 bytes),
    /// depending on how the key was created.
    private static func pkcs8PrivateKeyInfo(_ key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        let raw = SecKeyCopyExternalRepresentation(key, &error) as Data?
        guard let raw, raw.count == 97 || raw.count == 32 else {
            print("meshage-cert: private key export gave \(raw.map { $0.count } ?? -1) bytes: \(error.map { String(describing: $0.takeRetainedValue()) } ?? "no error")")
            throw P12Error.keyExportFailed
        }
        let scalar: Data
        let point: Data?
        if raw.count == 97 {
            point = raw.prefix(65)     // 0x04 || X || Y
            scalar = raw.suffix(32)
        } else {
            scalar = raw
            point = nil                // ECPrivateKey's [1] publicKey is optional
        }

        var parts: [Data] = [integer(1), octetString(Data(scalar))]
        if let point {
            parts.append(explicitContext(1, bitString(Data(point))))
        }
        let ecPrivateKey = sequence(parts)
        return sequence([
            integer(0),
            sequence([
                oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]),           // id-ecPublicKey
                oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]),     // prime256v1
            ]),
            octetString(ecPrivateKey),
        ])
    }

    // MARK: MacData (RFC 7292 Appendix B key derivation)

    private static func macData(authSafeData: Data, salt: Data, iterations: Int) -> Data {
        // MAC key via the PKCS#12 KDF (Appendix B), then HMAC-SHA1 over the
        // authenticated-safe DER. MacData = { mac DigestInfo, macSalt, iterations }.
        let key = pkcs12KDF(password: "meshage", salt: salt, iterations: iterations, id: 3, length: 20)
        let digest = HMAC<Insecure.SHA1>.authenticationCode(for: authSafeData, using: SymmetricKey(data: key))
        let digestInfo = sequence([
            sequence([oid(oidSHA1), null()]),
            octetString(Data(digest)),
        ])
        return sequence([
            digestInfo,
            octetString(salt),
            bigPositiveInteger(iterations),
        ])
    }

    /// DER INTEGER from a non-negative Int (minimal bytes, high bit handled).
    private static func bigPositiveInteger(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var v = value
        repeat { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 } while v > 0
        if bytes.first.map({ $0 >= 0x80 }) == true { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    /// PKCS#12 KDF (RFC 7292 B.2): id 1 = IV, 2 = encryption key, 3 = MAC key.
    /// Uses the plain hash H (not HMAC).
    private static func pkcs12KDF(password: String, salt: Data, iterations: Int, id: UInt8, length: Int) -> Data {
        // Password as BMPString (UTF-16BE, two zero terminator bytes).
        var pw = Data()
        for scalar in password.unicodeScalars {
            pw.append(UInt8((scalar.value >> 8) & 0xFF))
            pw.append(UInt8(scalar.value & 0xFF))
        }
        pw.append(contentsOf: [0, 0])

        let v = 64 // SHA-1 block size in bytes
        let u = 20 // SHA-1 output size

        func resize(_ d: Data, to n: Int) -> Data {
            guard !d.isEmpty else { return Data(repeating: 0, count: n) }
            var out = Data(capacity: n)
            while out.count < n { out.append(d) }
            return out.prefix(n)
        }

        let D = Data(repeating: id, count: v)
        let S = resize(salt, to: v * ((salt.count + v - 1) / v))
        let P = resize(pw, to: v * ((pw.count + v - 1) / v))
        var I = S + P

        var result = Data()
        while result.count < length {
            var a = Data(Insecure.SHA1.hash(data: D + I))
            for _ in 1..<iterations {
                a = Data(Insecure.SHA1.hash(data: a))
            }
            result.append(a)

            if result.count >= length { break }
            // B = resize(A, v); each v-byte segment of I: I_n = (I_n + B) mod 2^(8v)
            var b = Data(capacity: v)
            while b.count < v { b.append(a) }
            let segments = I.count / v
            var newI = Data(capacity: I.count)
            for s in 0..<segments {
                let start = I.index(I.startIndex, offsetBy: s * v)
                let seg = I[start..<I.index(start, offsetBy: v)]
                var carry = 0
                var sum = [UInt8]()
                for i in stride(from: v - 1, through: 0, by: -1) {
                    let x = Int(seg[seg.index(seg.startIndex, offsetBy: i)]) + Int(b[i]) + carry
                    sum.insert(UInt8(x & 0xFF), at: 0)
                    carry = x >> 8
                }
                newI.append(contentsOf: sum)
            }
            I = newI
        }
        return result.prefix(length)
    }

    /// AES-256-CBC with PKCS#7 padding via CommonCrypto.
    private static func aes256CBC(encript: Bool, key: Data, iv: Data, data: Data) -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    data.withUnsafeBytes { dataPtr in
                        CCCrypt(
                            encript ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, kCCKeySizeAES256,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outPtr.count, &moved
                        )
                    }
                }
            }
        }
        precondition(status == kCCSuccess, "AES-CBC failed (\(status))")
        return out.prefix(moved)
    }

    // MARK: DER primitives (kept local so this file is self-contained)

    private static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
        return Data([UInt8(0x80 | bytes.count)]) + Data(bytes)
    }

    private static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    private static func sequence(_ parts: [Data]) -> Data {
        tlv(0x30, parts.reduce(into: Data()) { $0.append($1) })
    }

    private static func integer(_ value: Int) -> Data {
        tlv(0x02, Data([UInt8(value)]))
    }

    private static func oid(_ bytes: [UInt8]) -> Data {
        tlv(0x06, Data(bytes))
    }

    private static func octetString(_ data: Data) -> Data { tlv(0x04, data) }

    private static func bitString(_ data: Data) -> Data { tlv(0x03, Data([0]) + data) }

    private static func null() -> Data { Data([0x05, 0x00]) }

    private static func explicitContext(_ n: UInt8, _ content: Data) -> Data {
        tlv(0xA0 | n, content)
    }

    /// SET OF Attribute — localKeyID only.
    private static func localKeyIDAttribute(_ id: Data) -> Data {
        sequence([oid(oidLocalKeyID), tlv(0x31, tlv(0x04, id))])
    }

    private static func attributes(_ list: [Data]) -> Data {
        tlv(0x31, list.reduce(into: Data()) { $0.append($1) })
    }

    private static func contentInfo(_ contentTypeOID: [UInt8], content: Data) -> Data {
        sequence([oid(contentTypeOID), explicitContext(0, content)])
    }
}
