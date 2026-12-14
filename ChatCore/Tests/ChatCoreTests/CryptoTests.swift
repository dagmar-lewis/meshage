import Crypto
import Foundation
import Testing
@testable import ChatCore

struct CryptoTests {
    @Test func sealedBoxRoundTrip() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()

        let plaintext = Data("attack at dawn".utf8)
        let sealed = try alice.seal(plaintext, to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        let opened = try bob.open(sealed, info: ChatCiphersuite.info("message"))

        #expect(opened == plaintext)
    }

    @Test func wrongRecipientCannotOpen() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let mallory = TestFactory.keystore()

        let sealed = try alice.seal(Data("secret".utf8), to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        #expect(throws: Error.self) {
            _ = try mallory.open(sealed, info: ChatCiphersuite.info("message"))
        }
    }

    @Test func wrongInfoFails() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let sealed = try alice.seal(Data("secret".utf8), to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        #expect(throws: Error.self) {
            _ = try bob.open(sealed, info: ChatCiphersuite.info("other"))
        }
    }

    @Test func ciphertextIsNonDeterministic() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let msg = Data("same message".utf8)
        let a = try alice.seal(msg, to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        let b = try alice.seal(msg, to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        #expect(a.ct != b.ct)
        #expect(a.enc != b.enc)
    }

    @Test func sealedBodyBase64RoundTrip() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let sealed = try alice.seal(Data("x".utf8), to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        let back = SealedBody(base64: sealed.base64)
        #expect(back == sealed)
    }

    @Test func malformedBundleRejectedOnDecode() throws {
        // Structurally-valid JSON whose key bytes are not valid P-256 points
        // must fail decode entirely (relay trust-boundary hardening).
        let bad = IdentityPublicBundle(signing: Data(repeating: 0xFF, count: 65),
                                       agreement: Data(repeating: 0xFF, count: 65))
        #expect(IdentityPublicBundle(base64: bad.base64) == nil)
    }

    @Test func identityBundleRoundTripAndFingerprint() throws {
        let alice = TestFactory.keystore()
        let bundle = alice.publicBundle

        let back = IdentityPublicBundle(base64: bundle.base64)
        #expect(back == bundle)
        #expect(back?.fingerprint == bundle.fingerprint)
        #expect(bundle.displayFingerprint.split(separator: " ").count == 4)
        #expect(bundle.displayFingerprint.count == 19) // 16 hex + 3 spaces

        // Fingerprint equals SHA-256 of the SPKI DER (spot-check derivation).
        let fp = bundle.fingerprint!
        let spki = Fingerprint.spkiDER(of: bundle.signingKey!)
        #expect(spki.count == 91)
        #expect(Data(SHA256.hash(data: spki)) == fp)
    }

    @Test func routingIDStable() throws {
        let alice = TestFactory.keystore()
        let id1 = Fingerprint.routingID(for: alice.publicBundle)
        let id2 = Fingerprint.routingID(for: alice.publicBundle)
        #expect(id1 == id2)
        #expect(id1.count == 64) // sha256 hex
    }

    @Test func innerPayloadRoundTrip() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()

        for payload in [
            InnerPayload(text: "hi there"),
            InnerPayload(receipt: ReceiptPayload(messageID: "m-1", state: .read)),
            InnerPayload(endpoints: [Endpoint(kind: .tailnet, host: "alice.tailnet.ts.net", port: 47474)]),
            InnerPayload(
                attachment: AttachmentMeta(
                    blobID: UUID().uuidString, name: "photo.jpg",
                    mimeType: "image/jpeg", size: 123_456,
                    sha256: String(repeating: "ab", count: 32)
                )
            ),
        ] {
            let sealed = try alice.seal(payload: payload, to: bob.publicBundle)
            let opened = try bob.openPayload(sealed)
            #expect(opened == payload)
        }
    }
}
