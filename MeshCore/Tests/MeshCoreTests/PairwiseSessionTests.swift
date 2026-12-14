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
}
