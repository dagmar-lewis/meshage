import Foundation
import MeshCore
import XCTest
@testable import Meshage

/// Linked devices (multi-device) end to end over real in-process relay hubs:
/// pairing, delegated fan-out to every device, self-sync copies, receipt
/// propagation across devices, groups with linked devices, and revocation.
final class LinkedDeviceTests: XCTestCase {
    private var relays: [InProcessRelay] = []
    private var devices: [TestDevice] = []

    override func tearDown() async throws {
        await MainActor.run {
            for device in devices { device.messages.stopRelay() }
            for relay in relays { relay.cleanup() }
        }
        devices = []
        relays = []
    }

    @MainActor
    private func makeRelay(_ url: String) throws -> InProcessRelay {
        let relay = try InProcessRelay(url: url)
        relays.append(relay)
        return relay
    }

    @MainActor
    private func makeDevice(_ relays: [InProcessRelay], home: InProcessRelay, alias: String) -> TestDevice {
        let device = TestDevice(relays: relays, home: home, alias: alias)
        devices.append(device)
        return device
    }

    @MainActor
    private func connected(_ devices: [TestDevice]) async throws {
        try await waitUntil("all relays connected") {
            devices.allSatisfy { $0.messages.relayState == .connected }
        }
    }

    /// Alice (primary) + Bob (single device) + a fresh iPad linked to Alice.
    @MainActor
    private func linkedSetup(relayURL: String = "https://relay-d.test") async throws -> (relay: InProcessRelay, alice: TestDevice, bob: TestDevice, ipad: TestDevice) {
        let relay = try makeRelay(relayURL)
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        let ipad = makeDevice([relay], home: relay, alias: "iPad")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start(); bob.start()
        try await connected([alice, bob])

        let invite = try XCTUnwrap(alice.messages.createDeviceLinkInvite(label: "Alice's iPad"))
        let routed = await ipad.messages.submitDeviceLinkRequest(invite: invite, label: "Alice's iPad")
        XCTAssertTrue(routed, "link request routed to the relay")
        try await waitUntil("primary sees the pending link request") {
            alice.messages.pendingDeviceLinkRequest != nil
        }
        let request = try XCTUnwrap(alice.messages.pendingDeviceLinkRequest)
        XCTAssertEqual(request.label, "Alice's iPad")
        XCTAssertEqual(request.deviceRoutingID, ipad.routingID)
        let approved = await alice.messages.approveDeviceLinkRequest(request)
        XCTAssertTrue(approved)

        try await waitUntil("ipad becomes a linked device of Alice's account") {
            ipad.identity.isLinkedDevice && ipad.identity.accountRoutingID == alice.routingID
        }
        try await waitUntil("ipad receives Alice's contacts") {
            ipad.store.contact(routingID: bob.routingID) != nil
        }
        try await waitUntil("bob learns about Alice's linked device") {
            bob.store.contact(routingID: alice.routingID)?.linkedDevices.contains { $0.routingID == ipad.routingID } == true
        }
        return (relay, alice, bob, ipad)
    }

    // MARK: Pairing

    @MainActor
    func testDeviceLinkRequiresMatchingPendingNonce() async throws {
        let relay = try makeRelay("https://relay-link.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let rogue = makeDevice([relay], home: relay, alias: "Rogue")
        alice.start(); rogue.start()
        try await connected([alice, rogue])

        let invite = try XCTUnwrap(alice.messages.createDeviceLinkInvite(label: "iPad"))
        // Wrong nonce: request is routed but the primary must ignore it.
        let forged = DeviceLinkInvite(primary: invite.primary, relay: invite.relay, nonce: "wrong-nonce", label: "iPad")
        _ = await rogue.messages.submitDeviceLinkRequest(invite: forged, label: "Rogue iPad")
        // Correct nonce from the real device works.
        let real = await rogue.messages.submitDeviceLinkRequest(invite: invite, label: "iPad")
        XCTAssertTrue(real)
        try await waitUntil("pending request appears") { alice.messages.pendingDeviceLinkRequest != nil }
        XCTAssertEqual(alice.messages.pendingDeviceLinkRequest?.nonce, invite.nonce)
        XCTAssertEqual(alice.messages.pendingDeviceLinkRequest?.deviceRoutingID, rogue.routingID)
    }

    // MARK: Fan-out + self-sync + receipts

    @MainActor
    func testLinkedDeviceFansOutSelfSyncsAndPropagatesReceipts() async throws {
        let (_, alice, bob, ipad) = try await linkedSetup()
        let aliceConv = alice.convID(with: bob)
        let bobConv = bob.convID(with: alice)
        let ipadConv = try XCTUnwrap(ipad.store.conversation(peerRoutingID: bob.routingID)?.id)

        // 1. Alice primary → Bob. Bob receives it; Alice's iPad gets a
        //    self-sync copy as outgoing.
        await alice.messages.send(convID: aliceConv, text: "hello bob")
        let sent = try XCTUnwrap(alice.outgoing(to: bob).first { $0.text == "hello bob" })
        try await waitUntil("bob receives alice's message") {
            bob.incoming(from: alice).contains { $0.text == "hello bob" }
        }
        let bobCopy = try XCTUnwrap(bob.incoming(from: alice).first { $0.text == "hello bob" })
        XCTAssertEqual(bobCopy.senderRoutingID, alice.routingID, "sender is the account identity")
        XCTAssertEqual(bobCopy.senderDeviceRoutingID, alice.routingID)
        XCTAssertEqual(bobCopy.id, sent.id, "canonical id shared across device copies")
        try await waitUntil("ipad receives the self-sync copy") {
            ipad.store.messages(in: ipadConv).contains { $0.text == "hello bob" && $0.isOutgoing }
        }
        let syncCopy = try XCTUnwrap(ipad.store.messages(in: ipadConv).first { $0.text == "hello bob" })
        XCTAssertEqual(syncCopy.id, sent.id)
        try await waitUntil("alice's message reaches delivered") {
            reached(alice.store.messageState(messageID: sent.id), .delivered)
        }

        // 2. Bob replies → fanned out to BOTH of Alice's devices.
        await bob.messages.send(convID: bobConv, text: "hey alice")
        let bobMsg = try XCTUnwrap(bob.outgoing(to: alice).first { $0.text == "hey alice" })
        try await waitUntil("alice primary receives bob's reply") {
            alice.incoming(from: bob).contains { $0.text == "hey alice" }
        }
        try await waitUntil("ipad also receives bob's reply") {
            ipad.store.messages(in: ipadConv).contains { $0.text == "hey alice" && !$0.isOutgoing }
        }
        let ipadIncoming = try XCTUnwrap(ipad.store.messages(in: ipadConv).first { $0.text == "hey alice" })
        XCTAssertEqual(ipadIncoming.senderRoutingID, bob.routingID)
        XCTAssertEqual(ipadIncoming.id, alice.store.messages(in: aliceConv).first { $0.text == "hey alice" }?.id)

        // 3. Alice's iPad sends → Bob receives it as Alice; the primary gets a
        //    self-sync copy.
        await ipad.messages.send(convID: ipadConv, text: "from ipad")
        let ipadSent = try XCTUnwrap(ipad.store.messages(in: ipadConv).first { $0.text == "from ipad" })
        try await waitUntil("bob receives ipad's message") {
            bob.incoming(from: alice).contains { $0.text == "from ipad" }
        }
        let bobFromIpad = try XCTUnwrap(bob.incoming(from: alice).first { $0.text == "from ipad" })
        XCTAssertEqual(bobFromIpad.senderRoutingID, alice.routingID)
        XCTAssertEqual(bobFromIpad.senderDeviceRoutingID, ipad.routingID)
        try await waitUntil("alice primary receives the self-sync copy") {
            alice.store.messages(in: aliceConv).contains { $0.text == "from ipad" && $0.isOutgoing }
        }
        try await waitUntil("ipad's message reaches sent") {
            reached(ipad.store.messageState(messageID: ipadSent.id), .sent)
        }

        // 4. Bob reads the thread: receipts reach each sending device and are
        //    forwarded to that device's siblings as canonical ids.
        bob.messages.markConversationRead(convID: bobConv)
        try await waitUntil("alice primary's message becomes read") {
            reached(alice.store.messageState(messageID: sent.id), .read)
        }
        try await waitUntil("ipad's self-sync copy of alice's message becomes read") {
            reached(ipad.store.messageState(messageID: sent.id), .read)
        }
        try await waitUntil("ipad's own message becomes read via bob's receipt") {
            reached(ipad.store.messageState(messageID: ipadSent.id), .read)
        }
        try await waitUntil("alice primary's self-sync copy becomes read") {
            reached(alice.store.messageState(messageID: ipadSent.id), .read)
        }

        // 5. iPad reads Bob's reply: its receipt goes to Bob's device.
        ipad.messages.markConversationRead(convID: ipadConv)
        try await waitUntil("bob's reply becomes read from ipad's receipt") {
            reached(bob.store.messageState(messageID: bobMsg.id), .read)
        }
    }

    @MainActor
    func testAttachmentFromLinkedDeviceReachesContactAndSibling() async throws {
        let (_, alice, bob, ipad) = try await linkedSetup(relayURL: "https://relay-d2.test")
        let ipadConv = try XCTUnwrap(ipad.store.conversation(peerRoutingID: bob.routingID)?.id)
        let payload = Data("linked device file".utf8)
        await ipad.messages.sendAttachment(convID: ipadConv, data: payload, name: "ipad.txt", mimeType: "text/plain")

        try await waitUntil("bob receives the attachment announcement") {
            bob.incoming(from: alice).contains { $0.kind == .attachment && $0.attachmentMeta?.name == "ipad.txt" }
        }
        let bobAttachment = try XCTUnwrap(bob.incoming(from: alice).first { $0.kind == .attachment })
        let meta = try XCTUnwrap(bobAttachment.attachmentMeta)
        let url = await bob.messages.blob.fetchAndStore(meta, peer: nil)
        let stored = try Data(contentsOf: XCTUnwrap(url))
        XCTAssertEqual(stored, payload)

        let aliceConv = alice.convID(with: bob)
        try await waitUntil("alice primary gets the self-sync attachment copy") {
            alice.store.messages(in: aliceConv).contains { $0.kind == .attachment && $0.attachmentMeta?.name == "ipad.txt" }
        }
    }

    // MARK: Groups with linked devices

    @MainActor
    func testGroupMessagesReachLinkedDevicesInBothDirections() async throws {
        let (_, alice, bob, ipad) = try await linkedSetup(relayURL: "https://relay-d3.test")
        let created = await alice.messages.createGroup(name: "Trip", memberRoutingIDs: [bob.routingID])
        let groupConvID = try XCTUnwrap(created)
        let groupID = try XCTUnwrap(alice.store.conversation(id: groupConvID)?.groupID)

        try await waitUntil("bob has the group") { bob.store.groupConversation(groupID: groupID) != nil }
        try await waitUntil("ipad has the group via self-sync") { ipad.store.groupConversation(groupID: groupID) != nil }
        let bobGroupID = try XCTUnwrap(bob.store.groupConversation(groupID: groupID)?.id)
        let ipadGroupID = try XCTUnwrap(ipad.store.groupConversation(groupID: groupID)?.id)

        // Alice primary → group: Bob and Alice's iPad both get it.
        await alice.messages.send(convID: groupConvID, text: "group hello")
        try await waitUntil("bob and ipad receive the group message") {
            bob.store.messages(in: bobGroupID).contains { $0.text == "group hello" }
                && ipad.store.messages(in: ipadGroupID).contains { $0.text == "group hello" && $0.isOutgoing }
        }

        // Bob replies: fan-out uses the member's delegated device list, so the
        // iPad receives it as an incoming group message from Alice's account.
        await bob.messages.send(convID: bobGroupID, text: "group reply")
        try await waitUntil("alice primary and ipad receive bob's group reply") {
            alice.store.messages(in: groupConvID).contains { $0.text == "group reply" }
                && ipad.store.messages(in: ipadGroupID).contains { $0.text == "group reply" && !$0.isOutgoing }
        }
        let ipadReply = try XCTUnwrap(ipad.store.messages(in: ipadGroupID).first { $0.text == "group reply" })
        XCTAssertEqual(ipadReply.senderRoutingID, bob.routingID)

        // iPad sends to the group: Bob gets it as Alice; the primary gets a
        // self-sync copy.
        await ipad.messages.send(convID: ipadGroupID, text: "from ipad group")
        try await waitUntil("bob and alice primary receive ipad's group message") {
            bob.store.messages(in: bobGroupID).contains { $0.text == "from ipad group" }
                && alice.store.messages(in: groupConvID).contains { $0.text == "from ipad group" && $0.isOutgoing }
        }
        let bobFromIpad = try XCTUnwrap(bob.store.messages(in: bobGroupID).first { $0.text == "from ipad group" })
        XCTAssertEqual(bobFromIpad.senderRoutingID, alice.routingID)
        XCTAssertEqual(bobFromIpad.senderDeviceRoutingID, ipad.routingID)
    }

    @MainActor
    func testGroupCreatedBeforeLinkingReachesNewDeviceAfterLink() async throws {
        let relay = try makeRelay("https://relay-d5.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        let ipad = makeDevice([relay], home: relay, alias: "iPad")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start(); bob.start()
        try await connected([alice, bob])

        // Group exists before any linked device.
        let created = await alice.messages.createGroup(name: "Old Group", memberRoutingIDs: [bob.routingID])
        let groupConvID = try XCTUnwrap(created)
        let groupID = try XCTUnwrap(alice.store.conversation(id: groupConvID)?.groupID)
        try await waitUntil("bob has the group") { bob.store.groupConversation(groupID: groupID) != nil }
        let bobGroupID = try XCTUnwrap(bob.store.groupConversation(groupID: groupID)?.id)

        // Link the iPad afterwards.
        let invite = try XCTUnwrap(alice.messages.createDeviceLinkInvite(label: "iPad"))
        _ = await ipad.messages.submitDeviceLinkRequest(invite: invite, label: "iPad")
        try await waitUntil("pending request") { alice.messages.pendingDeviceLinkRequest != nil }
        let request = try XCTUnwrap(alice.messages.pendingDeviceLinkRequest)
        let approved = await alice.messages.approveDeviceLinkRequest(request)
        XCTAssertTrue(approved)
        try await waitUntil("ipad is linked and has the old group") {
            ipad.identity.isLinkedDevice && ipad.store.groupConversation(groupID: groupID) != nil
        }
        let ipadGroupID = try XCTUnwrap(ipad.store.groupConversation(groupID: groupID)?.id)

        // Bob's next group message must reach both Alice devices now that the
        // member entry carries her new device.
        await bob.messages.send(convID: bobGroupID, text: "old group reply")
        try await waitUntil("both alice devices receive bob's group reply") {
            alice.store.messages(in: groupConvID).contains { $0.text == "old group reply" }
                && ipad.store.messages(in: ipadGroupID).contains { $0.text == "old group reply" }
        }
    }

    // MARK: History backfill

    @MainActor
    func testNewLinkedDeviceGetsHistoryFromBeforeLinking() async throws {
        let relay = try makeRelay("https://relay-d6.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        let ipad = makeDevice([relay], home: relay, alias: "iPad")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start(); bob.start()
        try await connected([alice, bob])
        let aliceConv = alice.convID(with: bob)
        let bobConv = bob.convID(with: alice)

        // History before any linked device exists: one sent, one received.
        await alice.messages.send(convID: aliceConv, text: "before link outgoing")
        try await waitUntil("bob receives pre-link message") {
            bob.incoming(from: alice).contains { $0.text == "before link outgoing" }
        }
        await bob.messages.send(convID: bobConv, text: "before link reply")
        try await waitUntil("alice receives pre-link reply") {
            alice.incoming(from: bob).contains { $0.text == "before link reply" }
        }
        let preLinkOutgoing = try XCTUnwrap(alice.outgoing(to: bob).first { $0.text == "before link outgoing" })
        let preLinkIncoming = try XCTUnwrap(alice.incoming(from: bob).first { $0.text == "before link reply" })

        // A group created before linking, with one message.
        let created = await alice.messages.createGroup(name: "Old Group", memberRoutingIDs: [bob.routingID])
        let groupConvID = try XCTUnwrap(created)
        let groupID = try XCTUnwrap(alice.store.conversation(id: groupConvID)?.groupID)
        try await waitUntil("bob has the pre-link group") { bob.store.groupConversation(groupID: groupID) != nil }
        let bobGroupID = try XCTUnwrap(bob.store.groupConversation(groupID: groupID)?.id)
        await alice.messages.send(convID: groupConvID, text: "before link group")
        try await waitUntil("bob receives the pre-link group message") {
            bob.store.messages(in: bobGroupID).contains { $0.text == "before link group" }
        }

        // Link the iPad afterwards.
        let invite = try XCTUnwrap(alice.messages.createDeviceLinkInvite(label: "iPad"))
        _ = await ipad.messages.submitDeviceLinkRequest(invite: invite, label: "iPad")
        try await waitUntil("pending request") { alice.messages.pendingDeviceLinkRequest != nil }
        let request = try XCTUnwrap(alice.messages.pendingDeviceLinkRequest)
        let approved = await alice.messages.approveDeviceLinkRequest(request)
        XCTAssertTrue(approved)
        try await waitUntil("ipad is linked") { ipad.identity.isLinkedDevice }

        // The iPad gets the pre-link 1:1 history with directions and ids intact.
        let ipadConv = try XCTUnwrap(ipad.store.conversation(peerRoutingID: bob.routingID)?.id)
        try await waitUntil("ipad receives 1:1 history backfill") {
            let texts = Set(ipad.store.messages(in: ipadConv).map(\.text))
            return texts.contains("before link outgoing") && texts.contains("before link reply")
        }
        let synced = ipad.store.messages(in: ipadConv)
        XCTAssertEqual(synced.filter { $0.text == "before link outgoing" }.first?.direction, "out")
        XCTAssertEqual(synced.filter { $0.text == "before link reply" }.first?.direction, "in")
        XCTAssertEqual(synced.first { $0.text == "before link outgoing" }?.id, preLinkOutgoing.id)
        XCTAssertEqual(synced.first { $0.text == "before link reply" }?.id, preLinkIncoming.id)
        XCTAssertEqual(synced.filter { $0.kind == .text }.count, 2, "no duplicate rows from backfill")

        // And the pre-link group history.
        let ipadGroupID = try XCTUnwrap(ipad.store.groupConversation(groupID: groupID)?.id)
        try await waitUntil("ipad receives group history backfill") {
            ipad.store.messages(in: ipadGroupID).contains { $0.text == "before link group" }
        }
        let groupCopy = try XCTUnwrap(ipad.store.messages(in: ipadGroupID).first { $0.text == "before link group" })
        XCTAssertTrue(groupCopy.isOutgoing)
        XCTAssertEqual(groupCopy.senderRoutingID, alice.routingID)

        // Live messages after linking append without duplicates.
        await alice.messages.send(convID: aliceConv, text: "after link")
        try await waitUntil("ipad gets the post-link message") {
            ipad.store.messages(in: ipadConv).contains { $0.text == "after link" }
        }
        XCTAssertEqual(ipad.store.messages(in: ipadConv).filter { $0.kind == .text }.count, 3)
    }

    // MARK: Revocation

    @MainActor
    func testRevokingDeviceStopsFanOutAndUnlinksIt() async throws {
        let (_, alice, bob, ipad) = try await linkedSetup(relayURL: "https://relay-d4.test")
        let accountDevices = alice.store.accountDevices()
        let ipadDevice = try XCTUnwrap(accountDevices.first { $0.routingID == ipad.routingID })
        XCTAssertFalse(ipadDevice.isPrimary)
        XCTAssertNotNil(ipadDevice.delegation)

        await alice.messages.revokeDevice(ipadDevice)
        try await waitUntil("bob removes the revoked device") {
            bob.store.contact(routingID: alice.routingID)?.linkedDevices.isEmpty == true
        }
        try await waitUntil("the revoked device unlinks itself") {
            !ipad.identity.isLinkedDevice
        }
        XCTAssertTrue(alice.store.accountDevices().allSatisfy { $0.routingID != ipad.routingID })

        // Bob's next message reaches Alice's primary only (and still delivers).
        let bobConv = bob.convID(with: alice)
        await bob.messages.send(convID: bobConv, text: "after revoke")
        try await waitUntil("alice primary receives the post-revoke message") {
            alice.incoming(from: bob).contains { $0.text == "after revoke" }
        }
        let sent = try XCTUnwrap(bob.outgoing(to: alice).first { $0.text == "after revoke" })
        try await waitUntil("post-revoke message confirmed") {
            reached(bob.store.messageState(messageID: sent.id), .delivered)
        }
    }
}
