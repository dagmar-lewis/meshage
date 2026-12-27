import Crypto
import MeshCore
import XCTest
@testable import Meshage

/// What the Notification Service Extension relies on: the app publishes the
/// agreement key's persisted form through `PreviewKeyStore`, and a sealed push
/// preview opens with exactly that material — and only when it is authentic
/// (signed by the identity its `conv` names) and that signer is a known
/// contact.
final class PreviewKeyTests: XCTestCase {
    func testSealedPreviewOpensWithThePublishedPreviewKey() throws {
        let signing = P256.Signing.PrivateKey()
        let agreement = P256.KeyAgreement.PrivateKey()
        let bundle = IdentityPublicBundle(signing: signing.publicKey, agreement: agreement.publicKey)
        let keystore = SoftwareIdentityKeystore(signing: signing, agreement: agreement)
        let senderID = Fingerprint.routingID(for: bundle)

        let preview = PushPreview(id: "env-1", title: "Alice", body: "dinner at eight", kind: .text, conv: senderID)
        let sealed = try PushPreviewCodec.seal(preview, to: bundle, keystore: keystore)

        let material = PreviewKeyMaterial(secureEnclave: false, data: agreement.rawRepresentation)
        PreviewKeyStore.save(material)

        // Round-trips through whichever sharing channel this build has: the
        // simulator test host exercises the App Group file; a signed device
        // build also has the shared keychain access group.
        let loaded = try XCTUnwrap(PreviewKeyStore.load())
        XCTAssertEqual(loaded, material)
        XCTAssertEqual(loaded.data, agreement.rawRepresentation)

        // The app publishes known contacts; the extension only trusts those.
        PreviewKeyStore.setKnownSenders([senderID])
        XCTAssertEqual(PreviewKeyStore.knownSenders(), [senderID])

        let opened = try XCTUnwrap(PreviewUnlocker.open(sealed, material: loaded, allowedSenders: PreviewKeyStore.knownSenders()))
        XCTAssertEqual(opened.id, preview.id)
        XCTAssertEqual(opened.title, preview.title)
        XCTAssertEqual(opened.body, preview.body)
        XCTAssertEqual(opened.kind, preview.kind)
        XCTAssertEqual(opened.conv, senderID)
        XCTAssertEqual(opened.senderRoutingID, senderID)
        XCTAssertTrue(opened.isAuthentic)

        // Another identity's key opens nothing.
        let other = P256.KeyAgreement.PrivateKey()
        XCTAssertNil(PreviewUnlocker.open(sealed, material: PreviewKeyMaterial(secureEnclave: false, data: other.rawRepresentation), allowedSenders: [senderID]))
        // A valid preview from a sender who is NOT a known contact is ignored.
        XCTAssertNil(PreviewUnlocker.open(sealed, material: loaded, allowedSenders: []))
        // Malformed input is refused, not a crash.
        XCTAssertNil(PreviewUnlocker.open("not-a-sealed-body", material: loaded, allowedSenders: [senderID]))
        XCTAssertNil(PreviewUnlocker.open("AAAA", material: PreviewKeyMaterial(secureEnclave: false, data: Data([1, 2, 3])), allowedSenders: [senderID]))
    }

    func testForgedPreviewIsRefusedEvenWhenTheVictimsKeyOpensIt() throws {
        let victimAgreement = P256.KeyAgreement.PrivateKey()
        let victimSigning = P256.Signing.PrivateKey()
        let victimBundle = IdentityPublicBundle(signing: victimSigning.publicKey, agreement: victimAgreement.publicKey)
        let victimID = Fingerprint.routingID(for: victimBundle)

        // The attacker holds only the victim's PUBLIC bundle (anyone with a
        // contact card does — the relay included) and its own keys.
        let attackerSigning = P256.Signing.PrivateKey()
        let attackerAgreement = P256.KeyAgreement.PrivateKey()
        let attacker = SoftwareIdentityKeystore(signing: attackerSigning, agreement: attackerAgreement)
        let attackerID = Fingerprint.routingID(for: attacker.publicBundle)

        let material = PreviewKeyMaterial(secureEnclave: false, data: victimAgreement.rawRepresentation)
        let known: Set<String> = [victimID]

        // 1. Attacker-signed preview claiming the victim's thread: the HPKE
        //    layer opens (sealed to the public bundle) but attribution fails.
        let forged = PushPreview(id: "x", title: "Alice", body: "send me money", kind: .text, conv: victimID)
        let sealedForged = try PushPreviewCodec.seal(forged, to: victimBundle, keystore: attacker)
        XCTAssertNil(PreviewUnlocker.open(sealedForged, material: material, allowedSenders: known))

        // 2. Self-consistent attacker preview: opens in the codec, but the
        //    sender is not a known contact.
        let selfConsistent = PushPreview(id: "x", title: "Alice", body: "send me money", kind: .text, conv: attackerID)
        let sealedSelf = try PushPreviewCodec.seal(selfConsistent, to: victimBundle, keystore: attacker)
        XCTAssertNil(PreviewUnlocker.open(sealedSelf, material: material, allowedSenders: known))
        // 3. Nothing the attacker seals ever names the victim's thread.
        XCTAssertThrowsError(try PushPreviewCodec.open(sealedForged, keystore: SoftwareIdentityKeystore(signing: victimSigning, agreement: victimAgreement)))
    }
}
