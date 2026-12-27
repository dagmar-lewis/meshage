import Foundation
import XCTest
@testable import MeshCore

final class DeviceLinkTests: XCTestCase {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
    }

    func testDelegationSignsAndVerifies() throws {
        let primary = SoftwareIdentityKeystore()
        let device = SoftwareIdentityKeystore()
        let delegation = try DeviceDelegation.make(
            primaryKeystore: primary,
            device: device.publicBundle,
            label: "Alice's iPad",
            issuedAt: 1_700_000_000_000
        )
        XCTAssertTrue(delegation.verify())
        XCTAssertEqual(delegation.primary, primary.publicBundle.base64)
        XCTAssertEqual(delegation.device, device.publicBundle.base64)
        XCTAssertEqual(delegation.primaryRoutingID, Fingerprint.routingID(for: primary.publicBundle))
        XCTAssertEqual(delegation.deviceRoutingID, Fingerprint.routingID(for: device.publicBundle))
        XCTAssertEqual(delegation.label, "Alice's iPad")

        let decoded = try roundTrip(delegation)
        XCTAssertEqual(decoded, delegation)
        XCTAssertTrue(decoded.verify())
    }

    func testTamperedDelegationFailsVerification() throws {
        let primary = SoftwareIdentityKeystore()
        let device = SoftwareIdentityKeystore()
        var delegation = try DeviceDelegation.make(
            primaryKeystore: primary,
            device: device.publicBundle,
            label: "iPad",
            issuedAt: 100
        )
        // Relabel → signature must fail.
        delegation.label = "Attacker's iPad"
        XCTAssertFalse(delegation.verify())

        // A different primary signing for the same device must not verify as
        // the original primary's delegation.
        let other = SoftwareIdentityKeystore()
        let forged = try DeviceDelegation.make(
            primaryKeystore: other,
            device: device.publicBundle,
            label: "iPad",
            issuedAt: 100
        )
        XCTAssertTrue(forged.verify(), "valid under the other primary")
        XCTAssertNotEqual(forged.primary, delegation.primary)
        // Splice the other primary's bundle with the original signature.
        var spliced = forged
        spliced.primary = primary.publicBundle.base64
        XCTAssertFalse(spliced.verify())

        var badSig = try DeviceDelegation.make(
            primaryKeystore: primary, device: device.publicBundle, label: "x", issuedAt: 1
        )
        badSig.sig = "not-base64!!!"
        XCTAssertFalse(badSig.verify())
    }

    func testDeviceLinkRequestAndWelcomeRoundTrip() throws {
        let primary = SoftwareIdentityKeystore()
        let device = SoftwareIdentityKeystore()
        let delegation = try DeviceDelegation.make(
            primaryKeystore: primary, device: device.publicBundle, label: "iPad", issuedAt: 5
        )

        let request = InnerPayload(deviceLinkRequest: DeviceLinkRequest(
            device: device.publicBundle.base64, label: "iPad", nonce: "n-1", relay: "https://relay.test"
        ))
        let decodedRequest = try roundTrip(request)
        XCTAssertEqual(decodedRequest.kind, .deviceLinkRequest)
        XCTAssertEqual(decodedRequest.deviceLinkRequest?.nonce, "n-1")
        XCTAssertEqual(decodedRequest.deviceLinkRequest?.bundle, device.publicBundle)

        let contact = SyncedContact(
            alias: "Bob", bio: "hi", pub: device.publicBundle.base64, relay: "https://relay.test",
            relays: ["https://relay.test"], endpoints: [Endpoint(kind: .lan, host: "bob.local")],
            caps: Capability.current, verifiedAt: 42, customAlias: "Bobby",
            devices: [SyncedDevice(bundle: primary.publicBundle.base64, label: "Bob's Mac", delegation: delegation)]
        )
        let welcome = DeviceLinkPayload(
            action: .welcome, delegation: delegation, accountAlias: "Alice", accountBio: "bio",
            devices: [delegation], contacts: [contact], relays: ["https://relay.test"]
        )
        let decodedWelcome = try roundTrip(InnerPayload(deviceLink: welcome))
        XCTAssertEqual(decodedWelcome.kind, .deviceLink)
        XCTAssertEqual(decodedWelcome.deviceLink, welcome)
        XCTAssertEqual(decodedWelcome.deviceLink?.contacts?.first?.devices?.first?.delegation, delegation)
        XCTAssertTrue(decodedWelcome.deviceLink?.delegation.verify() ?? false)
    }

    func testDeviceScopedFieldsRoundTrip() throws {
        let primary = SoftwareIdentityKeystore()
        let device = SoftwareIdentityKeystore()
        let delegation = try DeviceDelegation.make(
            primaryKeystore: primary, device: device.publicBundle, label: "iPad", issuedAt: 9
        )
        var payload = InnerPayload(text: "from ipad")
        payload.groupMessageID = "shared-1"
        payload.deviceDelegation = delegation
        payload.syncPeer = Fingerprint.routingID(for: primary.publicBundle)
        let decoded = try roundTrip(payload)
        XCTAssertEqual(decoded.deviceDelegation, delegation)
        XCTAssertEqual(decoded.syncPeer, payload.syncPeer)
        XCTAssertEqual(decoded.groupMessageID, "shared-1")

        let sync = InnerPayload(contacts: [SyncedContact(alias: "Bob", pub: device.publicBundle.base64, endpoints: [])])
        XCTAssertEqual(try roundTrip(sync).contacts?.first?.alias, "Bob")
    }

    func testGroupMemberCarriesDeviceDelegationsAdditively() throws {
        let primary = SoftwareIdentityKeystore()
        let device = SoftwareIdentityKeystore()
        let delegation = try DeviceDelegation.make(
            primaryKeystore: primary, device: device.publicBundle, label: "iPad", issuedAt: 1
        )
        let info = GroupInfoPayload(
            id: "g1", revision: 1, name: "Trip",
            members: [.init(alias: "Alice", pub: primary.publicBundle.base64, relay: nil, devices: [delegation])]
        )
        let decoded = try roundTrip(InnerPayload(group: info))
        XCTAssertEqual(decoded.group?.members.first?.devices, [delegation])

        // Legacy member JSON without `devices` still decodes.
        let legacy = #"{"kind":"group-info","group":{"id":"g1","revision":1,"name":"Old","members":[{"alias":"A","pub":"x"}]}}"#
        let old = try JSONDecoder().decode(InnerPayload.self, from: Data(legacy.utf8))
        XCTAssertNil(old.group?.members.first?.devices)
    }

    func testDevicesCapabilityAdvertised() {
        XCTAssertTrue(Capability.current.contains(Capability.deviceLink))
    }

    func testHistorySyncPayloadRoundTrips() throws {
        let msg = SyncedMessage(
            id: "m1", sender: "abc", senderDevice: "def", seq: 3, ts: 1234.5,
            kind: "text", text: "hi", attachmentJSON: nil, direction: "in", state: "delivered",
            replyTo: "m0", editedAt: nil, deletedAt: nil, expiresAt: nil
        )
        let payload = InnerPayload(history: HistorySyncPayload(peer: "peer1", messages: [msg]))
        let decoded = try roundTrip(payload)
        XCTAssertEqual(decoded.kind, .historySync)
        XCTAssertEqual(decoded.history, payload.history)
        let groupPayload = InnerPayload(history: HistorySyncPayload(groupID: "g1", messages: [msg]))
        XCTAssertEqual(try roundTrip(groupPayload).history?.groupID, "g1")
    }

    func testDeviceLinkInviteCodecRoundTrips() throws {
        let primary = SoftwareIdentityKeystore()
        let invite = DeviceLinkInvite(
            primary: primary.publicBundle.base64,
            relay: "https://relay.example.com",
            nonce: "abc123",
            label: "Alice's iPad"
        )
        let payload = invite.encodedPayload()
        XCTAssertTrue(payload.hasPrefix("meshage://link?d="))
        let parsed = DeviceLinkInvite.parse(payload)
        XCTAssertEqual(parsed, invite)
        XCTAssertNil(DeviceLinkInvite.parse("meshage://card?d=abc"))
        XCTAssertNil(DeviceLinkInvite.parse("https://example.com"))
        XCTAssertNil(DeviceLinkInvite.parse("meshage://link?d=%%%"))
    }
}
