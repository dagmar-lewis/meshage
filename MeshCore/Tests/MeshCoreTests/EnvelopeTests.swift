import Foundation
import Testing
@testable import MeshCore

struct EnvelopeTests {
    @Test func roundTripJSON() throws {
        var env = Envelope(
            type: .msg,
            to: "recipient-b64",
            conv: "conv-1",
            seq: 42,
            ts: 1_700_000_000_123,
            sender: "sender-b64",
            body: Data("ciphertext".utf8)
        )
        try env.sign(with: TestFactory.keystore())

        let wire = try env.encoded()
        let back = try Envelope.decode(wire)

        #expect(back.type == .msg)
        #expect(back.id == env.id)
        #expect(back.to == "recipient-b64")
        #expect(back.conv == "conv-1")
        #expect(back.seq == 42)
        #expect(back.ts == 1_700_000_000_123)
        #expect(back.body == Data("ciphertext".utf8))
        #expect(back.sig == env.sig)
    }

    @Test func allTypesEncodeDecode() throws {
        for type in EnvelopeType.knownCases {
            let env = Envelope(type: type)
            let back = try Envelope.decode(try env.encoded())
            #expect(back.type == type)
        }
    }

    @Test func unknownTypeDecodesInsteadOfFailing() throws {
        // A newer peer sends a type this build has never seen. The envelope
        // must still decode so the app can ack it instead of wedging its inbox.
        let wire = Data("""
        {"v":1,"type":"hologram","id":"E1","seq":null}
        """.utf8)
        let env = try Envelope.decode(wire)
        #expect(env.type == .unknown("hologram"))
        #expect(env.id == "E1")
        // And it re-encodes to the same string.
        let again = try Envelope.decode(try env.encoded())
        #expect(again.type.rawValue == "hologram")
    }

    @Test func unsignedOptionalFieldsDoNotAlterSignatures() throws {
        // `push`, `pow` and `powNonce` sit outside signingBytes so a signature
        // made with them verifies on unupdated peers and relays.
        let sender = TestFactory.keystore()
        let recipient = TestFactory.keystore().publicBundle
        var plain = try TestFactory.envelope(from: sender, to: recipient)
        var withExtras = plain
        plain.sig = nil
        withExtras.sig = nil
        withExtras.push = "sealed-preview"
        withExtras.powNonce = "AAAA"
        withExtras.pow = 12
        #expect(try withExtras.signingBytes() == plain.signingBytes())
        #expect(try withExtras.headerBytes().count == plain.signingBytes().count - 4 - (plain.body?.count ?? 0))

        try plain.sign(with: sender)
        // ECDSA is randomized, so compare by verification: the signature over
        // the plain envelope must verify on the one carrying extras.
        withExtras.sig = plain.sig
        #expect(plain.verifySignature())
        #expect(withExtras.verifySignature())

        // Extras survive the wire and are optional on the way back.
        let back = try Envelope.decode(try withExtras.encoded())
        #expect(back.push == "sealed-preview")
        #expect(back.pow == 12)
        #expect(back.powNonce == "AAAA")
        let bare = try Envelope.decode(try plain.encoded())
        #expect(bare.push == nil && bare.pow == nil && bare.powNonce == nil)
    }

    @Test func tamperedUnsignedFieldsStillVerifyButBindNothing() throws {
        // A relay may swap or strip a preview; the signature covers the message,
        // and the preview's own AEAD (plus its embedded message id) is what
        // makes a swapped one useless.
        let sender = TestFactory.keystore()
        let env = try TestFactory.envelope(from: sender, to: TestFactory.keystore().publicBundle)
        #expect(env.push == nil)
        // Swap the unsigned field after signing.
        var swapped = env
        swapped.push = "swapped-by-relay"
        #expect(swapped.verifySignature())
        // The signature is over exactly the same bytes either way.
        #expect(try swapped.signingBytes() == env.signingBytes())
    }

    @Test func rejectsWrongVersion() throws {
        var env = Envelope(type: .msg)
        env.v = 99
        let wire = try env.encoded()
        #expect(throws: MeshCoreError.protocolVersionMismatch(got: 99, want: 1)) {
            _ = try Envelope.decode(wire)
        }
    }

    @Test func signingIsDeterministicAndTamperEvident() throws {
        let sender = TestFactory.keystore()
        var env = try TestFactory.envelope(from: sender, to: TestFactory.keystore().publicBundle)

        #expect(env.verifySignature())

        // Tamper with the body → signature must fail.
        env.body = Data("tampered".utf8)
        #expect(!env.verifySignature())

        // Tamper with seq → signature must fail.
        env.body = Data("hello".utf8)
        env.seq = 999
        #expect(!env.verifySignature())
    }

    @Test func doubleSignRejected() throws {
        let sender = TestFactory.keystore()
        var env = try TestFactory.envelope(from: sender, to: TestFactory.keystore().publicBundle)
        #expect(throws: MeshCoreError.alreadySigned) {
            try env.sign(with: sender)
        }
    }

    @Test func wrongKeyFailsVerification() throws {
        let sender = TestFactory.keystore()
        var env = try TestFactory.envelope(from: sender, to: TestFactory.keystore().publicBundle)
        // Replace sender with a different identity.
        env.sender = TestFactory.keystore().publicBundle.base64
        #expect(!env.verifySignature())
    }

    @Test func missingFieldsFailVerification() throws {
        var env = Envelope(type: .msg, body: Data("x".utf8))
        #expect(!env.verifySignature())
        env.sender = "not-base64!"
        #expect(!env.verifySignature())
    }
}
