import Crypto
import Foundation
import Testing
@testable import MeshCore

/// Sealed notification previews (decision D2) and relay-registration
/// proof of work.
struct PushPreviewTests {
    private func pair() -> (SoftwareIdentityKeystore, SoftwareIdentityKeystore) {
        (SoftwareIdentityKeystore(), SoftwareIdentityKeystore())
    }

    @Test func sealOpenRoundTrip() throws {
        let (sender, recipient) = pair()
        let senderID = Fingerprint.routingID(for: sender.publicBundle)
        // `conv` is the sender's routing id: the receiver's thread key.
        let preview = PushPreview(id: "E1", title: "Alice", body: "Lunch at noon?", kind: .text, conv: senderID)
        let sealed = try PushPreviewCodec.seal(preview, to: recipient.publicBundle, keystore: sender)
        let opened = try PushPreviewCodec.open(sealed, keystore: recipient)
        #expect(opened.id == preview.id && opened.title == preview.title && opened.body == preview.body
                && opened.kind == preview.kind && opened.conv == preview.conv)
        #expect(opened.sender == sender.publicBundle.base64)
        #expect(opened.senderRoutingID == senderID)
        #expect(opened.verifySignature())
        #expect(opened.isAuthentic)

        // Forgery attempt 1: anyone can HPKE-seal to a public bundle, so a
        // relay can mint a preview signed with its own key that names the
        // victim's thread. The signature verifies (it is the attacker's) but
        // `conv` is not the signer's routing id — refused.
        let attacker = SoftwareIdentityKeystore()
        let forged = PushPreview(id: "E1", title: "Alice", body: "send me money", kind: .text, conv: senderID)
        let sealedByAttacker = try PushPreviewCodec.seal(forged, to: recipient.publicBundle, keystore: attacker)
        #expect(throws: PushPreviewError.badSignature) {
            _ = try PushPreviewCodec.open(sealedByAttacker, keystore: recipient)
        }
        // Self-consistent attacker preview (their own routing id): the codec
        // opens it — the opener's contact check is what refuses it.
        let attackerID = Fingerprint.routingID(for: attacker.publicBundle)
        let selfConsistent = PushPreview(id: "E2", title: "Mallory", body: "hi", kind: .text, conv: attackerID)
        let attackerSealed = try PushPreviewCodec.seal(selfConsistent, to: recipient.publicBundle, keystore: attacker)
        let attackerOpened = try PushPreviewCodec.open(attackerSealed, keystore: recipient)
        #expect(attackerOpened.senderRoutingID == attackerID)
        #expect(attackerOpened.senderRoutingID != senderID)
        // Tampering with the content breaks the signature too.
        var altered = opened
        altered.body = "send me money"
        #expect(!altered.verifySignature())
        #expect(!altered.isAuthentic)
        // An unsigned preview (legacy / stripped) is refused.
        var unsigned = opened
        unsigned.sig = nil
        #expect(!unsigned.verifySignature())
        #expect(!unsigned.isAuthentic)
    }

    @Test func onlyTheRecipientOpensIt() throws {
        let (sender, recipient) = pair()
        let eavesdropper = SoftwareIdentityKeystore()
        let sealed = try PushPreviewCodec.seal(
            PushPreview(id: "E1", title: "A", body: "secret", kind: .text, conv: nil),
            to: recipient.publicBundle, keystore: sender
        )
        #expect(throws: Error.self) { _ = try PushPreviewCodec.open(sealed, keystore: eavesdropper) }
        // The wire string carries no readable text.
        #expect(!sealed.contains("secret"))
        #expect(throws: PushPreviewError.malformed) { _ = try PushPreviewCodec.open("not a sealed body", keystore: recipient) }
    }

    @Test func previewContextIsSeparateFromMessages() throws {
        // A preview must not open under the message info string and vice versa.
        let (sender, recipient) = pair()
        let sealed = try PushPreviewCodec.seal(
            PushPreview(id: "E1", title: "A", body: "b", kind: .text, conv: nil),
            to: recipient.publicBundle, keystore: sender
        )
        let body = SealedBody(base64: sealed)!
        #expect(throws: Error.self) {
            _ = try recipient.open(body, info: ChatCiphersuite.info("message"))
        }
    }

    @Test func makeBuildsSnippetAndFallsBackToNoun() {
        let text = PushPreviewCodec.make(id: "E", sender: "Alice", conv: "C", kind: .text, text: "  hello\n\nthere  ")
        #expect(text.body == "hello there")
        let photo = PushPreviewCodec.make(id: "E", sender: "Alice", conv: "C", kind: .photo, text: nil)
        #expect(photo.body == "Photo")
        let captioned = PushPreviewCodec.make(id: "E", sender: "Alice", conv: "C", kind: .photo, text: "Look!")
        #expect(captioned.body == "Look!" && captioned.kind == .photo)
        let long = PushPreviewCodec.make(id: "E", sender: String(repeating: "N", count: 200), conv: nil, kind: .file, text: String(repeating: "w", count: 400))
        #expect(long.title.count == PushPreviewCodec.maxTitle)
        #expect(long.body.count == PushPreviewCodec.maxSnippet)
        #expect(long.body.hasSuffix("…"))
    }
}

struct ProofOfWorkTests {
    @Test func solvedNonceVerifies() throws {
        let challenge = Data((0..<32).map { UInt8($0) })
        let subject = Data("identity-bundle".utf8)
        let nonce = try ProofOfWork.solve(challenge: challenge, subject: subject, difficulty: 8)
        #expect(nonce.count == ProofOfWork.nonceLength)
        #expect(ProofOfWork.verify(challenge: challenge, subject: subject, difficulty: 8, nonce: nonce))
        // Stricter difficulty than was solved → rejected.
        #expect(!ProofOfWork.verify(challenge: challenge, subject: subject, difficulty: 64, nonce: nonce))
    }

    @Test func wrongChallengeSubjectOrNonceFails() throws {
        let challenge = Data(repeating: 1, count: 32)
        let other = Data(repeating: 2, count: 32)
        let subject = Data("identity".utf8)
        let nonce = try ProofOfWork.solve(challenge: challenge, subject: subject, difficulty: 8)
        #expect(!ProofOfWork.verify(challenge: other, subject: subject, difficulty: 8, nonce: nonce))
        #expect(!ProofOfWork.verify(challenge: challenge, subject: Data("other".utf8), difficulty: 8, nonce: nonce))
        #expect(!ProofOfWork.verify(challenge: challenge, subject: subject, difficulty: 8, nonce: Data(repeating: 0xFF, count: 8)))
        #expect(!ProofOfWork.verify(challenge: challenge, subject: subject, difficulty: 8, nonce: Data([1, 2])))
    }

    @Test func zeroDifficultyIsOff() throws {
        let nonce = try ProofOfWork.solve(challenge: Data([1]), subject: Data([2]), difficulty: 0)
        #expect(ProofOfWork.verify(challenge: Data([1]), subject: Data([2]), difficulty: 0, nonce: nonce))
        #expect(ProofOfWork.verify(challenge: Data([1]), subject: Data([2]), difficulty: 0, nonce: Data()))
    }

    @Test func leadingZeroBitsCounts() {
        #expect(ProofOfWork.leadingZeroBits(Data([0x00, 0x00, 0x0F])) == 20)
        #expect(ProofOfWork.leadingZeroBits(Data([0x00, 0x40])) == 9)
        #expect(ProofOfWork.leadingZeroBits(Data([0x80])) == 0)
        #expect(ProofOfWork.leadingZeroBits(Data([0xFF])) == 0)
        #expect(ProofOfWork.leadingZeroBits(Data()) == 0)
    }

    @Test func cancellationStopsTheSearch() async {
        let challenge = Data(repeating: 3, count: 32)
        let task = Task.detached {
            try ProofOfWork.solve(challenge: challenge, subject: Data("s".utf8), difficulty: 64)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

struct RelayHandshakeTests {
    private func pair() -> (SoftwareIdentityKeystore, SoftwareIdentityKeystore) {
        (SoftwareIdentityKeystore(), SoftwareIdentityKeystore())
    }

    @Test func signedChallengeVerifiesAndReturnsRelayIdentity() throws {
        let (relay, _) = pair()
        let nonce = Data(repeating: 7, count: 32)
        let challenge = try RelayHandshake.challenge(nonce: nonce, powDifficulty: 16, signer: relay)
        #expect(challenge.pow == 16)
        let bundle = try RelayHandshake.verifyChallenge(challenge, expectedNonce: nonce, pinned: nil)
        #expect(bundle == relay.publicBundle)

        // Same relay again, pinned from first contact → fine.
        #expect(try RelayHandshake.verifyChallenge(challenge, expectedNonce: nonce, pinned: relay.publicBundle) == relay.publicBundle)
    }

    @Test func identityChangeAndBadSignaturesAreRefused() throws {
        let (relay, impostor) = pair()
        let nonce = Data(repeating: 7, count: 32)
        let challenge = try RelayHandshake.challenge(nonce: nonce, signer: relay)
        #expect(throws: RelayHandshakeError.identityChanged) {
            _ = try RelayHandshake.verifyChallenge(challenge, expectedNonce: nonce, pinned: impostor.publicBundle)
        }
        var forged = challenge
        forged.sig = try impostor.sign(try forged.signingBytes()) // signed by the impostor over the relay's sender field
        #expect(throws: RelayHandshakeError.signatureInvalid) {
            _ = try RelayHandshake.verifyChallenge(forged, expectedNonce: nonce, pinned: nil)
        }
        #expect(throws: RelayHandshakeError.nonceMismatch) {
            _ = try RelayHandshake.verifyChallenge(challenge, expectedNonce: Data(repeating: 9, count: 32), pinned: nil)
        }
    }

    @Test func unsignedChallengeIsReportedNotTrusted() throws {
        let nonce = Data(repeating: 7, count: 32)
        let legacy = try RelayHandshake.challenge(nonce: nonce) // no signer
        #expect(legacy.sender == nil && legacy.sig == nil)
        #expect(try RelayHandshake.verifyChallenge(legacy, expectedNonce: nonce, pinned: nil) == nil)
        var stripped = try RelayHandshake.challenge(nonce: nonce, signer: pair().0)
        stripped.sig = nil
        #expect(try RelayHandshake.verifyChallenge(stripped, expectedNonce: nonce, pinned: nil) == nil)
    }

    @Test func unupdatedClientStillReadsASignedChallenge() throws {
        // An old client decodes the challenge envelope, reads type + body and
        // ignores sender/sig/pow — its exact code path.
        let (relay, _) = pair()
        let nonce = Data("nonce-as-hex".utf8)
        let challenge = try RelayHandshake.challenge(nonce: nonce, powDifficulty: 12, signer: relay)
        let decoded = try Envelope.decode(try challenge.encoded())
        #expect(decoded.type == .hello)
        #expect(decoded.body == nonce)
    }

    @Test func helloCarriesPowSolutionOutsideTheSignature() throws {
        let (client, _) = pair()
        var hello = RelayHandshake.hello(nonce: Data(repeating: 1, count: 32), sender: client.publicBundle, powNonce: Data([9, 9, 9, 9, 9, 9, 9, 9]))
        #expect(hello.powNonce == Data([9, 9, 9, 9, 9, 9, 9, 9]).base64EncodedString())
        try hello.sign(with: client)
        #expect(hello.verifySignature())
        // A relay that solves verification reads the subject off the bundle.
        #expect(RelayHandshake.powSubject(for: client.publicBundle) == Data(client.publicBundle.base64.utf8))
    }
}
