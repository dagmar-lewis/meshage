import Testing
import Foundation
@testable import MeshCore

/// TURN REST credentials (draft-uberti-behave-turn-rest-00) + HMAC-SHA1.
@Suite struct TURNCredentialTests {

    @Test func hmacSHA1MatchesRFC2202Vectors() {
        // RFC 2202 / well-known vector: key "key", the lazy-dog message.
        let mac = HMACSHA1.authenticate(
            message: Data("The quick brown fox jumps over the lazy dog".utf8),
            key: Data("key".utf8)
        )
        #expect(mac.hexString == "de7c9b85b8b78aa6bc8a7a36f70a90701c9db4d9")

        // RFC 2202 test case 1: key = 20 × 0x0b, data "Hi There".
        let long = HMACSHA1.authenticate(
            message: Data("Hi There".utf8),
            key: Data(repeating: 0x0b, count: 20)
        )
        #expect(long.hexString == "b617318655057264e28bc0b6fb378c8ef146be00")
    }

    @Test func hmacSHA1HandlesOversizeKeys() {
        // RFC 2202 test case 6: 80-byte key of 0xaa — forces the hash path.
        let mac = HMACSHA1.authenticate(
            message: Data("Test Using Larger Than Block-Size Key - Hash Key First".utf8),
            key: Data(repeating: 0xaa, count: 80)
        )
        #expect(mac.hexString == "aa4ae5e15272d00e95705637ce8a3b55ed402112")
    }

    @Test func mintedCredentialsMatchTheScheme() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (username, credential) = TURNCredentials.mint(secret: "sekrit", ttl: 600, at: now)
        // Username is the expiry timestamp.
        #expect(username == "1700000600")
        // Credential = base64(HMAC-SHA1(secret, username)).
        let expected = HMACSHA1.authenticate(message: Data(username.utf8), key: Data("sekrit".utf8))
        #expect(credential == expected.base64EncodedString())
        // A user id becomes "<expiry>:<user>" (coturn's usercombo form).
        let withUser = TURNCredentials.mint(secret: "sekrit", ttl: 600, at: now, userID: "alice")
        #expect(withUser.username == "1700000600:alice")
    }
}
