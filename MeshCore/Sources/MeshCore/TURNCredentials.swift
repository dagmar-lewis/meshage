import Crypto
import Foundation

/// HMAC-SHA1 — needed for the TURN REST credential scheme. swift-crypto does
/// not expose HMAC over legacy digests, so this is a standard RFC 2104
/// implementation over `Insecure.SHA1` (block size 64).
public enum HMACSHA1 {
    /// Authentication tag of `message` under `key`.
    public static func authenticate(message: Data, key: Data) -> Data {
        // Keys longer than the block size are replaced by their digest.
        var keyBlock = key.count > blockSize ? Data(Insecure.SHA1.hash(data: key)) : key
        keyBlock.append(contentsOf: [UInt8](repeating: 0, count: blockSize - keyBlock.count))

        var innerPad = keyBlock.map { $0 ^ 0x36 }
        var outerPad = keyBlock.map { $0 ^ 0x5c }
        innerPad.append(contentsOf: [UInt8](message))
        var inner = Insecure.SHA1()
        inner.update(data: Data(innerPad))
        let innerDigest = inner.finalize()
        outerPad.append(contentsOf: [UInt8](innerDigest))
        var outer = Insecure.SHA1()
        outer.update(data: Data(outerPad))
        return Data(outer.finalize())
    }

    static let blockSize = 64
}

/// Time-limited TURN credentials (PLAN-v5 §3/§6.5): the standard "TURN REST
/// API" scheme from draft-uberti-behave-turn-rest-00 —
///   username   = "<expiry-unix-seconds>[:<userID>]"
///   credential = base64(HMAC-SHA1(secret, username))
/// The relay mints these from a shared secret; coturn validates them with
/// `use-auth-secret` + `static-auth-secret`. An allocation outlives credential
/// expiry, so short TTLs are safe for in-flight calls.
public enum TURNCredentials {
    public static func mint(
        secret: String,
        ttl: TimeInterval,
        at now: Date = Date(),
        userID: String = ""
    ) -> (username: String, credential: String) {
        let expiry = Int64(now.timeIntervalSince1970 + ttl)
        let username = userID.isEmpty ? "\(expiry)" : "\(expiry):\(userID)"
        let mac = HMACSHA1.authenticate(message: Data(username.utf8), key: Data(secret.utf8))
        return (username, mac.base64EncodedString())
    }
}
