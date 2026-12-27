import Foundation
import XCTest
@testable import MeshCore

final class GroupPayloadTests: XCTestCase {
    private func roundTrip(_ payload: InnerPayload) throws -> InnerPayload {
        let data = try JSONEncoder().encode(payload)
        return try JSONDecoder().decode(InnerPayload.self, from: data)
    }

    func testGroupInfoCarriesStableIDRelayAndMemberBundles() throws {
        let a = SoftwareIdentityKeystore()
        let b = SoftwareIdentityKeystore()
        let info = GroupInfoPayload(
            id: "group-123",
            revision: 3,
            name: "Trip",
            members: [
                .init(alias: "Alice", pub: a.publicBundle.base64, relay: "https://relay-a.test"),
                .init(alias: "Bob", pub: b.publicBundle.base64, relay: nil),
            ]
        )
        let decoded = try roundTrip(InnerPayload(group: info))
        XCTAssertEqual(decoded.kind, .groupInfo)
        XCTAssertEqual(decoded.group, info)
        XCTAssertEqual(decoded.group?.id, "group-123")
        XCTAssertEqual(decoded.group?.members[0].relay, "https://relay-a.test")
        XCTAssertEqual(decoded.group?.members[0].routingID, Fingerprint.routingID(for: a.publicBundle))
        XCTAssertEqual(decoded.group?.members[1].routingID, Fingerprint.routingID(for: b.publicBundle))
    }

    func testGroupInfoDecodesLegacyPayloadWithoutID() throws {
        let json = #"{"kind":"group-info","group":{"revision":1,"name":"Old","members":[{"alias":"A","pub":"x"}]}}"#
        let decoded = try JSONDecoder().decode(InnerPayload.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.kind, .groupInfo)
        XCTAssertEqual(decoded.group?.id, "")
        XCTAssertEqual(decoded.group?.revision, 1)
    }

    func testGroupScopedPayloadCarriesGroupAndMessageIDs() throws {
        var payload = InnerPayload(text: "hello group")
        payload.groupID = "group-123"
        payload.groupMessageID = "msg-abc"
        payload.replyTo = "msg-earlier"
        let decoded = try roundTrip(payload)
        XCTAssertEqual(decoded.kind, .text)
        XCTAssertEqual(decoded.text, "hello group")
        XCTAssertEqual(decoded.groupID, "group-123")
        XCTAssertEqual(decoded.groupMessageID, "msg-abc")
        XCTAssertEqual(decoded.replyTo, "msg-earlier")
    }

    func testGroupControlPayloadsRoundTripWithGroupID() throws {
        var reaction = InnerPayload(reaction: ReactionPayload(messageID: "m1", emoji: "👍"))
        reaction.groupID = "g1"
        XCTAssertEqual(try roundTrip(reaction).groupID, "g1")

        var edit = InnerPayload(edit: EditPayload(messageID: "m1", text: "new"))
        edit.groupID = "g1"
        XCTAssertEqual(try roundTrip(edit).edit?.text, "new")

        var disappear = InnerPayload(disappear: DisappearingTimer(seconds: 3600))
        disappear.groupID = "g1"
        XCTAssertEqual(try roundTrip(disappear).disappear?.seconds, 3600)
    }

    func testLegacyPayloadHasNilGroupFields() throws {
        let decoded = try roundTrip(InnerPayload(text: "one to one"))
        XCTAssertNil(decoded.groupID)
        XCTAssertNil(decoded.groupMessageID)
        XCTAssertNil(decoded.group)
    }

    func testGroupsCapabilityAdvertised() {
        XCTAssertTrue(Capability.current.contains(Capability.groups))
    }

    func testContactCardRelayFailoverListRoundTrips() throws {
        let identity = SoftwareIdentityKeystore()
        let card = ContactCard(
            pub: identity.publicBundle.base64,
            alias: "Alice",
            relay: "https://primary.test",
            relays: ["https://primary.test", "https://backup.test"]
        )
        try card.validate()
        XCTAssertEqual(card.allRelays, ["https://primary.test", "https://backup.test"])
        let parsed = try CardCodec.parse(CardCodec.qrPayload(for: card))
        guard case let .card(decoded) = parsed else { return XCTFail("expected card") }
        XCTAssertEqual(decoded.relays, ["https://primary.test", "https://backup.test"])
        XCTAssertEqual(decoded.allRelays, ["https://primary.test", "https://backup.test"])
    }

    func testContactCardRejectsNonHTTPBackupRelay() {
        let identity = SoftwareIdentityKeystore()
        let card = ContactCard(
            pub: identity.publicBundle.base64,
            alias: "Alice",
            relay: "https://primary.test",
            relays: ["ftp://backup.test"]
        )
        XCTAssertThrowsError(try card.validate())
    }

    func testRelayInvitePayloadParses() throws {
        let payload = CardCodec.relayInvitePayload(for: "https://relay.example.com")
        guard case let .relayInvite(url) = try CardCodec.parse(payload) else {
            return XCTFail("expected relay invite")
        }
        XCTAssertEqual(url.absoluteString, "https://relay.example.com")
        XCTAssertThrowsError(try CardCodec.parse("meshage://relay?url=not a url"))
        XCTAssertThrowsError(try CardCodec.parse("meshage://relay"))
    }

    func testLegacyCardWithoutRelaysStillDecodes() throws {
        let identity = SoftwareIdentityKeystore()
        let json = """
        {"v":2,"pub":"\(identity.publicBundle.base64)","alias":"Old","relay":"https://r.test","endpoints":[]}
        """
        let card = try JSONDecoder().decode(ContactCard.self, from: Data(json.utf8))
        try card.validate()
        XCTAssertNil(card.relays)
        XCTAssertEqual(card.allRelays, ["https://r.test"])
    }
}
