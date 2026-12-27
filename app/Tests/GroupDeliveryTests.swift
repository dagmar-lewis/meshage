import MeshCore
import XCTest
@testable import Meshage

/// Fan-out groups (M4) end to end over a real in-process relay hub:
/// membership sync, per-member sealing, replies, receipts, rich controls,
/// attachments and renames.
final class GroupDeliveryTests: XCTestCase {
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

    @MainActor
    private func groupConv(_ device: TestDevice, groupID: String) -> Conversation? {
        device.store.groupConversation(groupID: groupID)
    }

    @MainActor
    private func messages(_ device: TestDevice, in convID: String) -> [Message] {
        device.store.messages(in: convID)
    }

    // MARK: Creation + membership

    @MainActor
    func testCreateGroupSyncsMembershipAndFansOutMessages() async throws {
        let relay = try makeRelay("https://relay-g.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        let carol = makeDevice([relay], home: relay, alias: "Carol")
        // Alice knows both; Bob and Carol only know Alice — they learn about
        // each other from the group state, not from their contact lists.
        alice.addContact(bob)
        alice.addContact(carol)
        bob.addContact(alice)
        carol.addContact(alice)
        alice.start(); bob.start(); carol.start()
        try await connected([alice, bob, carol])

        let created = await alice.messages.createGroup(name: "Trip", memberRoutingIDs: [bob.routingID, carol.routingID])
        let convID = try XCTUnwrap(created)
        let conv = try XCTUnwrap(alice.store.conversation(id: convID))
        XCTAssertTrue(conv.isGroup)
        XCTAssertEqual(conv.title, "Trip")
        let groupID = try XCTUnwrap(conv.groupID)
        XCTAssertEqual(conv.groupMembers.count, 3)
        XCTAssertTrue(conv.groupMembers.contains { $0.routingID == alice.routingID })

        // Bob and Carol receive group-info and create the same group thread.
        try await waitUntil("bob and carol have the group") {
            self.groupConv(bob, groupID: groupID) != nil && self.groupConv(carol, groupID: groupID) != nil
        }
        let bobGroup = try XCTUnwrap(groupConv(bob, groupID: groupID))
        let carolGroup = try XCTUnwrap(groupConv(carol, groupID: groupID))
        XCTAssertEqual(bobGroup.title, "Trip")
        XCTAssertEqual(bobGroup.groupMembers.count, 3)
        XCTAssertTrue(bobGroup.member(routingID: carol.routingID) != nil, "members carry every bundle for fan-out")
        XCTAssertEqual(carolGroup.title, "Trip")
        // A system notice announces the add.
        XCTAssertTrue(messages(bob, in: bobGroup.id).contains { $0.kind == .system && ($0.text ?? "").contains("Trip") })

        // Alice sends one message: one sealed copy per member, one row locally.
        await alice.messages.send(convID: convID, text: "hello team")
        let sent = try XCTUnwrap(messages(alice, in: convID).first { $0.kind == .text })
        XCTAssertEqual(sent.text, "hello team")
        XCTAssertEqual(alice.store.groupFanouts(messageID: sent.id).count, 2, "one copy per other member")

        try await waitUntil("bob and carol receive the group message") {
            self.messages(bob, in: bobGroup.id).contains { $0.text == "hello team" }
                && self.messages(carol, in: carolGroup.id).contains { $0.text == "hello team" }
        }
        let bobCopy = try XCTUnwrap(messages(bob, in: bobGroup.id).first { $0.text == "hello team" })
        let carolCopy = try XCTUnwrap(messages(carol, in: carolGroup.id).first { $0.text == "hello team" })
        XCTAssertEqual(bobCopy.id, sent.id, "canonical group message id is shared across copies")
        XCTAssertEqual(carolCopy.id, sent.id)
        XCTAssertEqual(bobCopy.senderRoutingID, alice.routingID)
        XCTAssertNotEqual(bobCopy.wireID, nil, "each copy keeps its per-member envelope id")
        XCTAssertNotEqual(bobCopy.wireID, carolCopy.wireID)

        // Relay confirms durability: all copies accepted → message sent.
        try await waitUntil("alice's group message reaches sent") {
            reached(alice.store.messageState(messageID: sent.id), .sent)
        }

        // Bob replies. Carol is not Bob's contact — group membership makes the
        // sender known and the copy still lands in Carol's group thread.
        await bob.messages.send(convID: bobGroup.id, text: "hi all")
        try await waitUntil("alice and carol receive bob's reply") {
            self.messages(alice, in: convID).contains { $0.text == "hi all" }
                && self.messages(carol, in: carolGroup.id).contains { $0.text == "hi all" }
        }
        let carolSeesBob = try XCTUnwrap(messages(carol, in: carolGroup.id).first { $0.text == "hi all" })
        XCTAssertEqual(carolSeesBob.senderRoutingID, bob.routingID)

        // Delivered + read receipts map back from per-member envelope ids.
        try await waitUntil("delivered receipts advance alice's message") {
            reached(alice.store.messageState(messageID: sent.id), .delivered)
        }
        bob.messages.markConversationRead(convID: bobGroup.id)
        try await waitUntil("bob's read receipt advances alice's message") {
            reached(alice.store.messageState(messageID: sent.id), .read)
        }

        // Everything drains: no queued mail left anywhere.
        try await waitUntil("all inboxes drained") {
            let a = await relay.inboxCount(alice.routingID)
            let b = await relay.inboxCount(bob.routingID)
            let c = await relay.inboxCount(carol.routingID)
            return a == 0 && b == 0 && c == 0
        }
    }

    // MARK: Rich controls

    @MainActor
    func testGroupEditReactionDeleteRenameAndAttachment() async throws {
        let relay = try makeRelay("https://relay-g2.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start(); bob.start()
        try await connected([alice, bob])

        let created = await alice.messages.createGroup(name: "Two", memberRoutingIDs: [bob.routingID])
        let convID = try XCTUnwrap(created)
        let groupID = try XCTUnwrap(alice.store.conversation(id: convID)?.groupID)
        try await waitUntil("bob has the group") { self.groupConv(bob, groupID: groupID) != nil }
        let bobConvID = try XCTUnwrap(groupConv(bob, groupID: groupID)?.id)

        await alice.messages.send(convID: convID, text: "first draft")
        try await waitUntil("bob got the message") {
            self.messages(bob, in: bobConvID).contains { $0.text == "first draft" }
        }
        let aliceMsg = try XCTUnwrap(messages(alice, in: convID).first { $0.text == "first draft" })

        // Edit.
        await alice.messages.editMessage(aliceMsg, newText: "final draft")
        try await waitUntil("bob sees the edit") {
            self.messages(bob, in: bobConvID).contains { $0.id == aliceMsg.id && $0.text == "final draft" && $0.editedAt != nil }
        }

        // Reaction.
        await bob.messages.sendReaction(to: aliceMsg.id, emoji: "👍", convID: bobConvID)
        try await waitUntil("alice sees bob's reaction") {
            alice.store.reactionsByMessage[aliceMsg.id]?.contains { $0.senderRoutingID == bob.routingID && $0.emoji == "👍" } ?? false
        }

        // Remote delete.
        let edited = try XCTUnwrap(alice.store.message(id: aliceMsg.id))
        await alice.messages.deleteForEveryone(edited)
        try await waitUntil("bob sees the tombstone") {
            bob.store.message(id: aliceMsg.id)?.deletedAt != nil
        }

        // Rename bumps the revision everywhere.
        await alice.messages.renameGroup(convID: convID, name: "Renamed")
        try await waitUntil("bob sees the rename") {
            self.groupConv(bob, groupID: groupID)?.title == "Renamed"
                && self.groupConv(bob, groupID: groupID)?.groupRevision == 2
        }

        // Attachment: ciphertext uploaded to the shared relay, announced to
        // the member, fetched and decrypted with the sealed content key.
        let payload = Data("group file contents".utf8)
        await alice.messages.sendAttachment(convID: convID, data: payload, name: "note.txt", mimeType: "text/plain")
        try await waitUntil("bob receives the attachment announcement") {
            self.messages(bob, in: bobConvID).contains { $0.kind == .attachment && $0.attachmentMeta?.name == "note.txt" }
        }
        let attachment = try XCTUnwrap(messages(bob, in: bobConvID).first { $0.kind == .attachment })
        let meta = try XCTUnwrap(attachment.attachmentMeta)
        let url = await bob.messages.blob.fetchAndStore(meta, peer: bob.identity.bundle)
        let stored = try Data(contentsOf: XCTUnwrap(url))
        XCTAssertEqual(stored, payload)
    }

    // MARK: Limits + store

    @MainActor
    func testGroupMemberCapIsTwenty() throws {
        let store = ChatStore(database: try AppDatabase.inMemory())
        let members: [GroupMember] = (0..<25).map { index in
            let identity = SoftwareIdentityKeystore()
            return GroupMember(
                routingID: Fingerprint.routingID(for: identity.publicBundle),
                alias: "M\(index)",
                bundle: identity.publicBundle.base64,
                relay: nil
            )
        }
        let conv = try XCTUnwrap(store.createGroup(name: "Big", members: members))
        XCTAssertEqual(conv.groupMembers.count, GroupLimits.maxMembers)
        XCTAssertEqual(GroupLimits.maxMembers, 20)
    }

    @MainActor
    func testOldGroupInfoRevisionIsIgnored() throws {
        let store = ChatStore(database: try AppDatabase.inMemory())
        let a = SoftwareIdentityKeystore()
        let b = SoftwareIdentityKeystore()
        let groupID = UUID().uuidString.lowercased()
        let v2 = GroupInfoPayload(
            id: groupID, revision: 2, name: "New",
            members: [.init(alias: "A", pub: a.publicBundle.base64), .init(alias: "B", pub: b.publicBundle.base64)]
        )
        let first = try XCTUnwrap(store.applyGroupInfo(v2, senderRoutingID: "x", ts: 1000))
        XCTAssertTrue(first.created)
        let stale = GroupInfoPayload(
            id: groupID, revision: 1, name: "Old",
            members: [.init(alias: "A", pub: a.publicBundle.base64)]
        )
        let second = try XCTUnwrap(store.applyGroupInfo(stale, senderRoutingID: "x", ts: 2000))
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.conversation.title, "New")
        XCTAssertEqual(second.conversation.groupMembers.count, 2)
    }
}
