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
        for type in EnvelopeType.allCases {
            let env = Envelope(type: type)
            let back = try Envelope.decode(try env.encoded())
            #expect(back.type == type)
        }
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
