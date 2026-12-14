import Crypto
import Foundation

/// Key fingerprint derivation, portable (no Security.framework).
///
/// The fingerprint is SHA-256 over the signing key's X.509 SubjectPublicKeyInfo
/// DER. That is deliberately the same quantity a TLS peer pins when verifying a
/// self-signed certificate whose key IS the identity key (PLAN §2), so one number
/// means "this identity" everywhere: contact cards, TLS pinning, relay routing.
public enum Fingerprint {

    /// P-256 SPKI DER: fixed 26-byte algorithm prefix + uncompressed point.
    /// Constructed by hand to stay portable (Linux relay has no Security.framework).
    public static func spkiDER(of key: P256.Signing.PublicKey) -> Data {
        var der = Data([
            0x30, 0x59, // SEQUENCE (89 bytes)
            0x30, 0x13, // SEQUENCE (algorithm)
            0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, // OID id-ecPublicKey
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, // OID prime256v1
            0x03, 0x42, 0x00, // BIT STRING, 66 bytes, 0 unused bits
            0x04, // uncompressed point
        ])
        let x963 = key.x963Representation // 0x04 || X || Y
        der.append(x963.dropFirst())
        return der
    }

    /// SHA-256 over the signing key's SPKI DER (the TLS pin value).
    public static func spkiSHA256(of key: P256.Signing.PublicKey) -> Data {
        Data(SHA256.hash(data: spkiDER(of: key)))
    }

    /// SHA-256 over the agreement key's SPKI DER (used for relay routing keys).
    public static func agreementSPKISHA256(of bundle: IdentityPublicBundle) -> Data? {
        guard let key = bundle.agreementKey else { return nil }
        var der = Data([
            0x30, 0x59,
            0x30, 0x13,
            0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
            0x03, 0x42, 0x00, 0x04,
        ])
        der.append(key.x963Representation.dropFirst())
        return Data(SHA256.hash(data: der))
    }

    /// Stable routing key for an identity (hex) — e.g. relay inbox names,
    /// push-gateway address mapping. Derived from the signing-key fingerprint.
    public static func routingID(for bundle: IdentityPublicBundle) -> String {
        guard let fp = bundle.fingerprint else { return "" }
        return fp.hexString
    }

    /// Group into 4-hex uppercase chunks for human comparison, e.g.
    /// `"9F3A 21C4 88B0 …"` — first `bytes` of the fingerprint (default 8 = 16 chars).
    public static func displayFormat(_ fingerprint: Data, bytes: Int = 8) -> String {
        let prefix = fingerprint.prefix(bytes)
        let hex = prefix.hexString.uppercased()
        var chunks: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            chunks.append(String(hex[i..<j]))
            i = j
        }
        return chunks.joined(separator: " ")
    }
}

public extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hexString: String) {
        let s = hexString.lowercased().replacingOccurrences(of: " ", with: "")
        guard s.count.isMultiple(of: 2), !s.isEmpty else { return nil }
        var data = Data(capacity: s.count / 2)
        var index = s.startIndex
        while index < s.endIndex {
            let next = s.index(after: index)
            guard let byte = UInt8(s[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = s.index(after: next)
        }
        self = data
    }
}
