import Crypto
import Foundation
import Testing
@testable import MeshCore

struct PairwiseSessionTests {
    /// Build two keystores from explicit agreement keys so ECDH on both sides
    /// derives the same shared secret.
    private func makePeerPair() -> (SoftwareIdentityKeystore, P256.KeyAgreement.PrivateKey,
                                    SoftwareIdentityKeystore, P256.KeyAgreement.PrivateKey) {
        let aAgree = P256.KeyAgreement.PrivateKey()
        let bAgree = P256.KeyAgreement.PrivateKey()
        let a = SoftwareIdentityKeystore(signing: .init(), agreement: aAgree)
        let b = SoftwareIdentityKeystore(signing: .init(), agreement: bAgree)
        return (a, aAgree, b, bAgree)
    }

    @Test func roundTripBothRoles() throws {
        let (a, aAgree, b, bAgree) = makePeerPair()

        // Direction-labeled contexts: "chain/<sender routingID>".
        let aID = Fingerprint.routingID(for: a.publicBundle)
        let bID = Fingerprint.routingID(for: b.publicBundle)
        let aliceSession = try SoftwareAgreementKey(aAgree).makeSession(with: b.publicBundle, context: aID)
        let bobSession = try SoftwareAgreementKey(bAgree).makeSession(with: a.publicBundle, context: bID)

        // Alice's send chain == Bob's recv chain for alice (same context label).
        let aliceSend = aliceSession.initialChainKey
        let bobRecv = try SoftwareAgreementKey(bAgree).makeSession(with: a.publicBundle, context: aID).initialChainKey
        #expect(aliceSend == bobRecv)

        let body = try aliceSession.seal(payload: InnerPayload(text: "hello bob"), chainKey: aliceSend)
        let payload = try bobSession.openPayload(body, chainKey: aliceSend)
        #expect(payload == InnerPayload(text: "hello bob"))

        // Reverse direction uses bob's own context.
        let bobSend = bobSession.initialChainKey
        let body2 = try bobSession.seal(payload: InnerPayload(text: "hi alice"), chainKey: bobSend)
        let payload2 = try aliceSession.openPayload(body2, chainKey: bobSend)
        #expect(payload2 == InnerPayload(text: "hi alice"))
    }

    @Test func samePlaintextEncryptsDifferently() throws {
        let session = PairwiseSession(sharedSecret: Data(repeating: 7, count: 32), context: "test")
        let chain = session.initialChainKey
        let a = try session.encrypt(Data("same".utf8), chainKey: chain)
        let b = try session.encrypt(Data("same".utf8), chainKey: chain)
        #expect(a != b) // random nonce
        #expect(try session.decrypt(a, chainKey: chain) == Data("same".utf8))
    }

    @Test func ratchetChainsAreUniqueAndRecoverable() throws {
        let session = PairwiseSession(sharedSecret: Data(repeating: 4, count: 32), context: "test")
        let c0 = session.initialChainKey
        let c1 = PairwiseSession.nextChainKey(c0)
        let c2 = PairwiseSession.nextChainKey(c1)
        #expect(c0 != c1 && c1 != c2 && c0 != c2)
        let body2 = try session.encrypt(Data("at-two".utf8), chainKey: c2)
        #expect(try session.decrypt(body2, chainKey: c2) == Data("at-two".utf8))
        // An older chain position cannot open a future message (forward secrecy shape).
        #expect(throws: Error.self) {
            _ = try session.decrypt(body2, chainKey: c0)
        }
    }

    @Test func garbageRejected() throws {
        let session = PairwiseSession(sharedSecret: Data(repeating: 9, count: 32), context: "test")
        let chain = session.initialChainKey
        #expect(throws: Error.self) {
            _ = try session.decrypt(Data(repeating: 0, count: 40), chainKey: chain)
        }
        #expect(throws: Error.self) {
            _ = try session.decrypt(Data(), chainKey: chain)
        }
    }

    // MARK: Bound (v2) bodies — header authenticated as AEAD additional data

    @Test func boundBodyRoundTripAndTamperEvidence() throws {
        let session = PairwiseSession(sharedSecret: Data(repeating: 5, count: 32), context: "test")
        let chain = session.initialChainKey
        let header = Data("header-as-signed".utf8)

        let bound = try session.encrypt(Data("bound".utf8), chainKey: chain, aad: header)
        #expect(PairwiseSession.isBoundBody(bound))
        #expect(try session.decrypt(bound, chainKey: chain, aad: header) == Data("bound".utf8))

        // Same key, different header (a relay moving the ciphertext into
        // another envelope) → authentication failure, never wrong plaintext.
        #expect(throws: Error.self) {
            _ = try session.decrypt(bound, chainKey: chain, aad: Data("other-header".utf8))
        }
        // Without any header at all it cannot be opened either.
        #expect(throws: Error.self) {
            _ = try session.decrypt(bound, chainKey: chain)
        }
    }

    @Test func unboundBodyStaysV1AndOpensEitherWay() throws {
        let session = PairwiseSession(sharedSecret: Data(repeating: 5, count: 32), context: "test")
        let chain = session.initialChainKey
        let plain = try session.encrypt(Data("v1".utf8), chainKey: chain)
        #expect(!PairwiseSession.isBoundBody(plain))
        // Layout is exactly the v1 wire shape: 12 nonce + ct + 16 tag.
        #expect(plain.count == 12 + 2 + 16)
        #expect(try session.decrypt(plain, chainKey: chain) == Data("v1".utf8))
        // A receiver that expects v2 from this peer still accepts v1.
        #expect(try session.decrypt(plain, chainKey: chain, aad: Data("any".utf8)) == Data("v1".utf8))
    }

    @Test func boundPayloadUsesEnvelopeHeader() throws {
        let (alice, aliceAgreement, bob, bobAgreement) = makePeerPair()
        let aID = Fingerprint.routingID(for: alice.publicBundle)
        let send = try SoftwareAgreementKey(aliceAgreement).makeSession(with: bob.publicBundle, context: aID)
        let recv = try SoftwareAgreementKey(bobAgreement).makeSession(with: alice.publicBundle, context: aID)

        var envelope = Envelope(type: .msg, to: bob.publicBundle.base64, conv: "c", seq: 1, ts: 7, sender: alice.publicBundle.base64)
        let header = try envelope.headerBytes()
        envelope.body = try send.seal(payload: InnerPayload(text: "bound to header"), chainKey: send.initialChainKey, aad: header)
        try envelope.sign(with: alice)
        #expect(envelope.verifySignature())

        let wire = try Envelope.decode(try envelope.encoded())
        let payload = try recv.openPayload(wire.body!, chainKey: recv.initialChainKey, aad: try wire.headerBytes())
        #expect(payload == InnerPayload(text: "bound to header"))
    }
}

/// Payload kinds and the richer `InnerPayload` fields.
struct InnerPayloadTests {
    private func sealOpen(_ payload: InnerPayload) throws -> InnerPayload {
        let aliceAgree = P256.KeyAgreement.PrivateKey()
        let bobAgree = P256.KeyAgreement.PrivateKey()
        let alice = SoftwareIdentityKeystore(signing: .init(), agreement: aliceAgree)
        let bob = SoftwareIdentityKeystore(signing: .init(), agreement: bobAgree)
        let aID = Fingerprint.routingID(for: alice.publicBundle)
        let send = try SoftwareAgreementKey(aliceAgree).makeSession(with: bob.publicBundle, context: aID)
        let recv = try SoftwareAgreementKey(bobAgree).makeSession(with: alice.publicBundle, context: aID)
        return try recv.openPayload(
            try send.seal(payload: payload, chainKey: send.initialChainKey),
            chainKey: recv.initialChainKey
        )
    }

    @Test func newKindsRoundTripThroughSeal() throws {
        let cases: [InnerPayload] = [
            InnerPayload(text: "a reply").with(replyTo: "m1"),
            InnerPayload(attachment: AttachmentMeta(blobID: "b", name: "a.png", mimeType: "image/png", size: 3, sha256: "00", key: "K"))
                .with(replyTo: "m2"),
            InnerPayload(reaction: ReactionPayload(messageID: "m3", emoji: "❤️")),
            InnerPayload(delete: DeletePayload(messageID: "m4")),
            InnerPayload(edit: EditPayload(messageID: "m5", text: "fixed")),
            InnerPayload(handoff: IdentityHandoffPayload(pub: TestFactory.keystore().publicBundle.base64)),
            InnerPayload(disappear: DisappearingTimer(seconds: 86_400)),
            InnerPayload(group: GroupInfoPayload(revision: 2, name: "Trip", members: [
                GroupInfoPayload.Member(alias: "Bob", pub: TestFactory.keystore().publicBundle.base64),
            ])),
            InnerPayload(profile: ProfilePayload(alias: "Alice", bio: "Tea and maps")),
        ]
        for payload in cases {
            #expect(try sealOpen(payload) == payload, "round trip failed for \(payload.kind.rawValue)")
        }
    }

    @Test func handoffNamesASuccessorBundle() {
        let successor = TestFactory.keystore().publicBundle
        let handoff = IdentityHandoffPayload(pub: successor.base64)
        #expect(handoff.successor == successor)
        #expect(IdentityHandoffPayload(pub: "garbage").successor == nil)
    }

    @Test func unknownKindDecodesLeniently() throws {
        let plaintext = Data("{\"kind\":\"telepathy\",\"text\":\"x\"}".utf8)
        let payload = try JSONDecoder().decode(InnerPayload.self, from: plaintext)
        #expect(payload.kind == .unknown("telepathy"))
        #expect(payload.text == "x")
        #expect(!payload.kind.isKnown)
    }

    @Test func legacyPayloadStillDecodes() throws {
        let legacy = Data("{\"kind\":\"text\",\"text\":\"hi\"}".utf8)
        let payload = try JSONDecoder().decode(InnerPayload.self, from: legacy)
        #expect(payload == InnerPayload(text: "hi"))
        // Legacy wire shape is unchanged: no new keys appear for a plain text message.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(data: try encoder.encode(payload), encoding: .utf8) == "{\"kind\":\"text\",\"text\":\"hi\"}")
    }

    @Test func batchReceiptCoversEveryIDOnce() {
        let receipt = ReceiptPayload.covering(["m1", "m2", "m3", "m1"], state: .read)
        #expect(receipt.messageID == "m1")
        #expect(receipt.allMessageIDs == ["m1", "m2", "m3"])
        // The single-message form older peers read is still there.
        #expect(receipt.messageIDs == ["m2", "m3", "m1"])
        #expect(ReceiptPayload(messageID: "only", state: .delivered).allMessageIDs == ["only"])
        #expect(ReceiptPayload.covering([], state: .read).allMessageIDs == [""])
    }

    @Test func attachmentCarriesContentKeyAndDuration() throws {
        var meta = AttachmentMeta(blobID: "b", name: "v.mp4", mimeType: "video/mp4", size: 10, sha256: "00")
        #expect(meta.key == nil && meta.durationMs == nil)
        meta.key = BlobCrypto.base64(BlobCrypto.randomContentKey())
        meta.durationMs = 4_200
        let encoder = JSONEncoder()
        let back = try JSONDecoder().decode(AttachmentMeta.self, from: try encoder.encode(meta))
        #expect(back.key == meta.key)
        #expect(BlobCrypto.contentKey(base64: back.key!)?.bitCount == 256)
        #expect(BlobCrypto.contentKey(base64: "short") == nil)
        #expect(back.durationMs == 4_200)
    }
}

extension InnerPayload {
    /// Test convenience: the same payload with a reply reference.
    func with(replyTo id: String) -> InnerPayload {
        var copy = self
        copy.replyTo = id
        return copy
    }
}
