import Crypto
import Foundation
import Testing
@testable import MeshCore

/// Relay identity rotation: a chain signed by the old key lets pinned clients
/// move to the new key, while an unsigned/forged chain still fails closed.
@Suite struct RelayRotationTests {
    @Test func validChainLetsPinnedClientFollowRotation() throws {
        let old = SoftwareIdentityKeystore()
        let new = SoftwareIdentityKeystore()
        let link = try RelayRotation.link(from: old, to: new.publicBundle)

        let challenge = try RelayHandshake.challenge(
            nonce: Data("nonce".utf8),
            signer: new,
            rotationChain: [link]
        )
        #expect(challenge.sender == new.publicBundle.base64)
        #expect(challenge.relayRotations == [link])
        // The challenge itself is signed by the NEW key.
        #expect(challenge.verifySignature())

        let verified = try RelayHandshake.verifyChallenge(
            challenge,
            expectedNonce: Data("nonce".utf8),
            pinned: old.publicBundle
        )
        #expect(verified == new.publicBundle)

        // A client pinned to the new key also accepts without needing the chain.
        #expect(try RelayHandshake.verifyChallenge(challenge, expectedNonce: nil, pinned: new.publicBundle) == new.publicBundle)
    }

    @Test func multiHopChainFromOldestPinWorks() throws {
        let a = SoftwareIdentityKeystore()
        let b = SoftwareIdentityKeystore()
        let c = SoftwareIdentityKeystore()
        let links = [
            try RelayRotation.link(from: a, to: b.publicBundle),
            try RelayRotation.link(from: b, to: c.publicBundle),
        ]
        let challenge = try RelayHandshake.challenge(nonce: Data("n".utf8), signer: c, rotationChain: links)
        #expect(try RelayHandshake.verifyChallenge(challenge, expectedNonce: nil, pinned: a.publicBundle) == c.publicBundle)
        #expect(try RelayHandshake.verifyChallenge(challenge, expectedNonce: nil, pinned: b.publicBundle) == c.publicBundle)
    }

    @Test func forgedOrUnrelatedChainStillFailsClosed() throws {
        let pinned = SoftwareIdentityKeystore()
        let attackerA = SoftwareIdentityKeystore()
        let attackerB = SoftwareIdentityKeystore()
        // Attacker signs a rotation from their own key to their other key — not pinned.
        let unrelated = try RelayRotation.link(from: attackerA, to: attackerB.publicBundle)
        let challenge = try RelayHandshake.challenge(nonce: Data("n".utf8), signer: attackerB, rotationChain: [unrelated])
        #expect(throws: RelayHandshakeError.identityChanged) {
            _ = try RelayHandshake.verifyChallenge(challenge, expectedNonce: nil, pinned: pinned.publicBundle)
        }

        // A forged link claiming the pinned sender with a bad signature.
        let real = SoftwareIdentityKeystore()
        let forged = RelayRotationLink(sender: pinned.publicBundle.base64, sig: unrelated.sig)
        let forgedChallenge = try RelayHandshake.challenge(nonce: Data("n".utf8), signer: real, rotationChain: [forged])
        #expect(throws: RelayHandshakeError.identityChanged) {
            _ = try RelayHandshake.verifyChallenge(forgedChallenge, expectedNonce: nil, pinned: pinned.publicBundle)
        }

        // A plain changed key with no chain still reports identityChanged.
        let noChain = try RelayHandshake.challenge(nonce: Data("n".utf8), signer: real)
        #expect(throws: RelayHandshakeError.identityChanged) {
            _ = try RelayHandshake.verifyChallenge(noChain, expectedNonce: nil, pinned: pinned.publicBundle)
        }
    }

    @Test func rotationLinksAreOutsideTheEnvelopeSignature() throws {
        let old = SoftwareIdentityKeystore()
        let new = SoftwareIdentityKeystore()
        let link = try RelayRotation.link(from: old, to: new.publicBundle)
        let plain = try RelayHandshake.challenge(nonce: Data("n".utf8), signer: new)
        var rotated = plain
        rotated.relayRotations = [link]
        #expect(try rotated.signingBytes() == plain.signingBytes())
        // Tampering with the unsigned chain is caught by chain verification,
        // not the envelope signature; a re-signed envelope could alter it, but
        // the chain only matters when a pin differs.
        let back = try Envelope.decode(try rotated.encoded())
        #expect(back.relayRotations == [link])
    }
}
