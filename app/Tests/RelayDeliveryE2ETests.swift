import MeshCore
import RelayCore
import XCTest
@testable import Meshage

/// End-to-end delivery tests: two (or three) real `MessageService` stacks over
/// real `RelayCore` hubs wired together in-process. No sockets, no mocks of
/// the protocol — the same hub, stores, limits and handshake the deployed
/// relay runs.
final class RelayDeliveryE2ETests: XCTestCase {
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
    private func makeRelay(
        _ url: String,
        signedChallenge: Bool = true,
        pins: MemoryPinStore = MemoryPinStore(),
        mutate: (inout RelayConfig) -> Void = { _ in }
    ) throws -> InProcessRelay {
        let relay = try InProcessRelay(url: url, pins: pins, signedChallenge: signedChallenge, mutate: mutate)
        relays.append(relay)
        return relay
    }

    @MainActor
    private func makeDevice(
        _ relays: [InProcessRelay], home: InProcessRelay?, alias: String = "Me",
        identity: SoftwareIdentity? = nil,
        connector: (any EndpointConnector)? = nil
    ) -> TestDevice {
        let device = TestDevice(relays: relays, home: home, alias: alias, identity: identity, connector: connector)
        devices.append(device)
        return device
    }

    @MainActor
    private func bothConnected(_ a: TestDevice, _ b: TestDevice) async throws {
        try await waitUntil("both relays connected") {
            a.messages.relayState == .connected && b.messages.relayState == .connected
        }
    }

    // MARK: Text delivery, confirmations, receipts

    @MainActor
    func testTextMessageDeliversEndToEndWithConfirmationsAndReceipts() async throws {
        let relay = try makeRelay("https://relay-a.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "hello bob")
        let sent = try XCTUnwrap(alice.outgoing(to: bob).first)
        XCTAssertEqual(sent.text, "hello bob")
        XCTAssertEqual(sent.direction, "out")

        // The relay confirms durability (relayReceived) — that is "sent".
        try await waitUntil("alice's message confirmed by the relay") {
            reached(alice.store.messageState(messageID: sent.id), .sent)
        }
        XCTAssertTrue(alice.store.pendingOutbox().isEmpty, "outbox cleared once the relay confirmed")

        // Bob receives, persists, then acks — the relay inbox empties.
        try await waitUntil("bob has the message") {
            bob.incoming(from: alice).first?.text == "hello bob"
        }
        let received = try XCTUnwrap(bob.incoming(from: alice).first)
        XCTAssertEqual(received.kind, .text)
        XCTAssertEqual(received.state, "delivered")
        try await waitUntil("bob acked at the relay") { await relay.inboxCount(bob.routingID) == 0 }

        // Bob's sealed delivered receipt reaches alice.
        try await waitUntil("delivered receipt reaches alice") {
            reached(alice.store.messageState(messageID: sent.id), .delivered)
        }

        // Bob opens the thread: ONE read receipt covers the message.
        let bobConv = bob.convID(with: alice)
        bx: do {
            let before = bob.store.conversation(id: bobConv)?.unreadCount
            XCTAssertEqual(before, 1)
        }
        bob.messages.markConversationRead(convID: bobConv)
        try await waitUntil("read receipt reaches alice") {
            reached(alice.store.messageState(messageID: sent.id), .read)
        }
        XCTAssertEqual(bob.store.conversation(id: bobConv)?.unreadCount, 0)
        // Nothing queued anywhere: everything was acked.
        try await waitUntil("both inboxes drained") {
            let atAlice = await relay.inboxCount(alice.routingID)
            let atBob = await relay.inboxCount(bob.routingID)
            return atAlice == 0 && atBob == 0
        }
    }

    // MARK: Backlog + cursor paging

    @MainActor
    func testOfflineRecipientDrainsLargeBacklogWithCursorPaging() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        try await waitUntil("alice connected") { alice.messages.relayState == .connected }

        let conv = alice.convID(with: bob)
        let count = 250 // three fetch pages (page size 100) on bob's side
        for i in 0..<count {
            await alice.messages.send(convID: conv, text: "m\(i)")
        }
        try await waitUntil("relay confirmed all \(count)") {
            alice.outgoing(to: bob).allSatisfy { $0.state != MessageDeliveryState.sending.rawValue }
        }
        XCTAssertEqual(alice.outgoing(to: bob).count, count)
        let queued = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(queued, count)

        // Offline recipient → the relay pushes (coalesced) so a device wakes.
        let pushes = relay.push.deliveries.filter { $0.routingID == bob.routingID }
        XCTAssertFalse(pushes.isEmpty, "offline recipient gets a push")

        bob.start()
        try await bothConnected(alice, bob)
        try await waitUntil("bob received \(count) messages") {
            bob.incoming(from: alice).count == count
        }
        let received = bob.incoming(from: alice).sorted { $0.seq < $1.seq }
        XCTAssertEqual(received.map(\.text), (0..<count).map { "m\($0)" })
        XCTAssertEqual(received.map(\.seq), Array(1...count))

        // Acked while connected: inbox empties.
        try await waitUntil("bob's inbox drained after acks") { await relay.inboxCount(bob.routingID) == 0 }

        // Bob's batched read receipt marks every one of alice's messages read.
        bob.messages.markConversationRead(convID: bob.convID(with: alice))
        try await waitUntil("alice sees all \(count) read") {
            alice.outgoing(to: bob).allSatisfy { reached($0.state, .read) }
        }
    }

    // MARK: Cross-relay routing

    @MainActor
    func testCrossRelayRoutingDeliversViaTheRecipientsRelay() async throws {
        let relayA = try makeRelay("https://relay-a.test")
        let relayB = try makeRelay("https://relay-b.test")
        let alice = makeDevice([relayA, relayB], home: relayA, alias: "Alice")
        let bob = makeDevice([relayA, relayB], home: relayB, alias: "Bob")
        // Their cards name their own relays: alice lives on A, bob on B.
        alice.addContact(bob, relayURL: relayB.url)
        bob.addContact(alice, relayURL: relayA.url)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        // Alice → Bob goes through B (Bob's inbox), never A.
        await alice.messages.send(convID: alice.convID(with: bob), text: "over to your relay")
        try await waitUntil("bob receives mail via his relay") {
            bob.incoming(from: alice).first?.text == "over to your relay"
        }
        try await waitUntil("alice's message confirmed") {
            reached(alice.outgoing(to: bob).first?.state, .delivered)
        }
        let bobInboxOnA = await relayA.inboxCount(bob.routingID)
        XCTAssertEqual(bobInboxOnA, 0, "nothing is queued for bob on alice's relay")
        let aliceInboxOnB = await relayB.inboxCount(alice.routingID)
        XCTAssertEqual(aliceInboxOnB, 0)

        // Bob → Alice goes through A (Alice's inbox).
        await bob.messages.send(convID: bob.convID(with: alice), text: "and back to yours")
        try await waitUntil("alice receives bob's reply") {
            alice.incoming(from: bob).first?.text == "and back to yours"
        }
        try await waitUntil("bob's reply confirmed") {
            reached(bob.outgoing(to: alice).first?.state, .sent)
        }
        try await waitUntil("alice's inbox on her own relay is drained") {
            await relayA.inboxCount(alice.routingID) == 0
        }
        try await waitUntil("nothing lingers for bob on his relay") {
            await relayB.inboxCount(bob.routingID) == 0
        }
    }

    @MainActor
    func testAttachmentUploadsToRecipientsRelayUnderRandomContentKey() async throws {
        let relayA = try makeRelay("https://relay-a.test")
        let relayB = try makeRelay("https://relay-b.test")
        let alice = makeDevice([relayA, relayB], home: relayA, alias: "Alice")
        let bob = makeDevice([relayA, relayB], home: relayB, alias: "Bob")
        alice.addContact(bob, relayURL: relayB.url)
        bob.addContact(alice, relayURL: relayA.url)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        let plaintext = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        await alice.messages.sendAttachment(
            convID: alice.convID(with: bob), data: plaintext,
            name: "photo.png", mimeType: "image/png", caption: "look"
        )
        try await waitUntil("bob has the attachment message") {
            bob.incoming(from: alice).first?.kind == .attachment
        }
        let message = try XCTUnwrap(bob.incoming(from: alice).first)
        let meta = try XCTUnwrap(message.attachmentMeta)
        XCTAssertEqual(message.text, "look")
        XCTAssertNotNil(meta.key, "new attachments carry a random content key sealed in the message")
        XCTAssertEqual(meta.sha256.count, 64)

        // The ciphertext landed on bob's relay only.
        let storedOnA = await relayA.blobs.totalBytes()
        XCTAssertEqual(storedOnA, 0, "alice's own relay never sees the blob")
        let storedOnB = await relayB.blobs.totalBytes()
        XCTAssertGreaterThan(storedOnB, 0)

        // The blob on the relay is ciphertext, not the plaintext (inspect
        // before the recipient's persisted-ack deletes it).
        let onRelay = try await relayB.blobs.get(id: meta.blobID, ttlDays: 7)
        XCTAssertNotEqual(onRelay, plaintext)
        XCTAssertEqual(onRelay.count, plaintext.count + 28, "nonce + ciphertext + tag")

        // Bob fetches, verifies the ciphertext hash, decrypts with the sealed key,
        // then acks so the relay can drop its copy. Both devices share one
        // simulator filesystem here, and Alice just cached her outgoing copy;
        // clear it to simulate Bob's separate device cache.
        try? FileManager.default.removeItem(at: BlobService.localURL(for: meta.blobID))
        let url = await bob.messages.blob.fetchAndStore(meta, peer: alice.identity.bundle)
        let local = try XCTUnwrap(url, "attachment fetched and decrypted")
        XCTAssertEqual(try Data(contentsOf: local), plaintext)
        XCTAssertFalse(bob.messages.blob.failures.contains(meta.blobID))
        // Recipient ack deleted the relay copy right after local persistence.
        let afterAck = try? await relayB.blobs.get(id: meta.blobID, ttlDays: 7)
        XCTAssertNil(afterAck, "recipient ack should remove the relay blob")
        try? FileManager.default.removeItem(at: local.deletingLastPathComponent())
    }

    // MARK: Blocking

    @MainActor
    func testBlockingIsSilentAtTheSenderAndDroppedAtTheRelay() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        // Bob blocks alice: the relay blocklist is told, so the inbox is
        // purged and later mail is dropped at the door.
        bob.messages.setBlocked(true, routingID: alice.routingID)
        try await waitUntil("relay blocklist has alice for bob") {
            await relay.blocklist.isBlocked(recipient: bob.routingID, sender: alice.routingID)
        }

        await alice.messages.send(convID: alice.convID(with: bob), text: "you cannot see this")
        let sent = try XCTUnwrap(alice.outgoing(to: bob).last)
        // The sender sees the same durable confirmation as anyone — it cannot
        // tell it was blocked.
        try await waitUntil("blocked mail still confirmed to the sender") {
            reached(alice.store.messageState(messageID: sent.id), .sent)
        }
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(bob.incoming(from: alice).isEmpty, "bob never stored the blocked message")
        let inbox = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(inbox, 0, "the relay dropped it before the inbox")

        // Unblock: mail flows again.
        bob.messages.setBlocked(false, routingID: alice.routingID)
        try await waitUntil("relay blocklist cleared") {
            await !relay.blocklist.isBlocked(recipient: bob.routingID, sender: alice.routingID)
        }
        await alice.messages.send(convID: alice.convID(with: bob), text: "after unblock")
        try await waitUntil("bob receives mail after unblock") {
            bob.incoming(from: alice).contains { $0.text == "after unblock" }
        }
    }

    // MARK: Message requests

    @MainActor
    func testStrangerMessageBecomesARequestAndIsAcked() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        // Alice knows bob; bob has never heard of alice.
        alice.addContact(bob)
        alice.start()
        try await waitUntil("alice connected") { alice.messages.relayState == .connected }

        await alice.messages.send(convID: alice.convID(with: bob), text: "  hi, we met at the conference  ")
        try await waitUntil("mail queued for bob") { await relay.inboxCount(bob.routingID) == 1 }

        bob.start()
        try await waitUntil("bob staged a request") { bob.store.pendingRequests.count == 1 }
        let request = try XCTUnwrap(bob.store.pendingRequests.first)
        XCTAssertEqual(request.senderRoutingID, alice.routingID)
        XCTAssertEqual(request.preview, "hi, we met at the conference")
        XCTAssertTrue(bob.incoming(from: alice).isEmpty, "a stranger's message is not in the inbox yet")
        // Staged, so acked: the relay stops redelivering it.
        try await waitUntil("staged request was acked at the relay") { await relay.inboxCount(bob.routingID) == 0 }

        // Bob accepts: contact + conversation appear and the message lands.
        await bob.messages.acceptRequests(from: alice.routingID)
        XCTAssertNotNil(bob.store.contact(routingID: alice.routingID))
        try await waitUntil("accepted message is in the thread") {
            bob.incoming(from: alice).first?.text?.trimmingCharacters(in: .whitespaces) == "hi, we met at the conference"
        }
        XCTAssertTrue(bob.store.pendingRequests.isEmpty)
        XCTAssertEqual(bob.incoming(from: alice).first?.state, "delivered")
    }

    @MainActor
    func testUndecryptableMailFromAStrangerIsDroppedAndAcked() async throws {
        let relay = try makeRelay("https://relay.test")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        bob.start()
        try await waitUntil("bob connected") { bob.messages.relayState == .connected }

        // A valid signature, a body nobody can open, from an unknown sender.
        let stranger = SoftwareIdentityKeystore()
        var envelope = Envelope(
            type: .msg,
            to: bob.identity.bundle.base64,
            seq: 1,
            ts: Int(Date().timeIntervalSince1970 * 1000),
            sender: stranger.publicBundle.base64,
            body: Data(repeating: 0x5A, count: 48)
        )
        try envelope.sign(with: stranger)
        _ = try await relay.inbox.enqueue(routingID: bob.routingID, envelope: envelope, maxInbox: 100, ttl: 3600)
        try await bob.messages.relayClient?.fetchPage()

        try await waitUntil("garbage mail was acked away") { await relay.inboxCount(bob.routingID) == 0 }
        XCTAssertTrue(bob.store.pendingRequests.isEmpty)
    }

    // MARK: Typing

    @MainActor
    func testTypingIndicatorTravelsAsAnEphemeralRelayFrame() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        alice.messages.setTyping(convID: alice.convID(with: bob))
        try await waitUntil("bob sees alice typing") {
            bob.messages.typingFrom.contains(alice.routingID)
        }
        // Never stored on the relay: the inbox stays empty.
        let inbox = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(inbox, 0)
    }

    // MARK: Sealed push previews

    @MainActor
    func testSealedPushPreviewRidesTheEnvelopeAndOnlyBobCanOpenIt() async throws {
        let relay = try makeRelay("https://relay.test") { config in
            config.pushCoalesceSeconds = 0 // one push per message for this test
        }
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob) // bob stays offline
        alice.start()
        try await waitUntil("alice connected") { alice.messages.relayState == .connected }

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "dinner at eight, bring the ledger")
        try await waitUntil("alice confirmed") {
            reached(alice.outgoing(to: bob).first?.state, .sent)
        }
        let sent = try XCTUnwrap(alice.outgoing(to: bob).first)

        let delivery = try XCTUnwrap(relay.push.deliveries.last { $0.routingID == bob.routingID && $0.kind == .alert })
        let sealed = try XCTUnwrap(delivery.context.preview, "the relay carries the sealed preview")
        XCTAssertEqual(delivery.context.conv, conv)

        // Only bob's identity opens it; it names the sender, snippet, thread.
        let preview = try PushPreviewCodec.open(sealed, keystore: bob.identity.keystore)
        XCTAssertEqual(preview.title, "Alice")
        XCTAssertEqual(preview.body, "dinner at eight, bring the ledger")
        XCTAssertEqual(preview.conv, alice.routingID, "the receiver's key for this thread: the sender's routing id")
        XCTAssertEqual(preview.id, sent.id)
        XCTAssertThrowsError(try PushPreviewCodec.open(sealed, keystore: alice.identity.keystore))

        // Turn previews off: the next message goes out without one.
        alice.store.setSetting(SettingKey.pushPreviews, "0")
        await alice.messages.send(convID: conv, text: "no preview for this one")
        try await waitUntil("second message queued") {
            alice.outgoing(to: bob).count == 2
                && alice.outgoing(to: bob).allSatisfy { reached($0.state, .sent) }
        }
        let deliveries = relay.push.deliveries.filter { $0.routingID == bob.routingID && $0.kind == .alert }
        let last = try XCTUnwrap(deliveries.last)
        XCTAssertNil(last.context.preview, "previews off: the relay pushes without one")
        XCTAssertEqual(deliveries.count, 2)
    }

    // MARK: Bound (v2) bodies

    @MainActor
    func testBoundBodyIsSentOnlyToPeersWhoseCardAdvertisesIt() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob") // newer build: caps include aad-1
        let legacy = makeDevice([relay], home: relay, alias: "Old Phone") // card from an old build: no caps
        alice.addContact(bob, caps: Capability.current)
        alice.addContact(legacy, caps: nil)

        alice.start()
        try await waitUntil("alice connected") { alice.messages.relayState == .connected }

        await alice.messages.send(convID: alice.convID(with: bob), text: "for bob")
        await alice.messages.send(convID: alice.convID(with: legacy), text: "for the old phone")
        try await waitUntil("both queued and confirmed") {
            reached(alice.outgoing(to: bob).first?.state, .sent)
                && reached(alice.outgoing(to: legacy).first?.state, .sent)
        }

        let queuedForBob = await relay.inbox.fetchAll(routingID: bob.routingID)
        let queuedForLegacy = await relay.inbox.fetchAll(routingID: legacy.routingID)
        let forBob = try XCTUnwrap(queuedForBob.first)
        let forLegacy = try XCTUnwrap(queuedForLegacy.first)
        XCTAssertTrue(PairwiseSession.isBoundBody(try XCTUnwrap(forBob.body)), "bob's card advertises aad-1")
        XCTAssertFalse(PairwiseSession.isBoundBody(try XCTUnwrap(forLegacy.body)), "old card: plain v1 body")
    }

    @MainActor
    func testBoundBodyFromAnUnadvertisedPeerIsDecryptedAndRecorded() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        // Alice's card for bob advertises aad-1 → she seals bound bodies.
        alice.addContact(bob, caps: Capability.current)
        // Bob's stored card for alice predates caps: he must still decrypt,
        // and remember that alice demonstrated the capability on the wire.
        bob.addContact(alice, caps: nil)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        await alice.messages.send(convID: alice.convID(with: bob), text: "bound and delivered")
        try await waitUntil("bob decrypted the bound body") {
            bob.incoming(from: alice).first?.text == "bound and delivered"
        }
        XCTAssertTrue(bob.store.contact(routingID: alice.routingID)?.capabilities.supports(Capability.aadBody) == true)
    }

    // MARK: Gaps after failed decryption

    @MainActor
    func testUndecryptableMailBecomesAVisibleGapAfterBoundedRetries() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "one")
        try await waitUntil("bob has the first message") {
            bob.incoming(from: alice).first?.text == "one"
        }
        XCTAssertEqual(bob.store.conversation(id: bob.convID(with: alice))?.recvSeqWatermark, 1)

        // A correctly signed envelope for seq 2 whose body is unreadable
        // (the sender's ratchet diverged — only alice's key can produce this).
        var bomb = Envelope(
            type: .msg,
            to: bob.identity.bundle.base64,
            conv: conv,
            seq: 2,
            ts: Int(Date().timeIntervalSince1970 * 1000),
            sender: alice.identity.bundle.base64,
            body: Data(repeating: 0xAB, count: 64)
        )
        try bomb.sign(with: alice.identity.keystore)
        _ = try await relay.inbox.enqueue(routingID: bob.routingID, envelope: bomb, maxInbox: 100, ttl: 3600)
        try await bob.messages.relayClient?.fetchPage()

        // Not acked while retries remain (the key state may still catch up)...
        try await waitUntil("gap divider appears after the bounded retries") {
            bob.store.message(id: "gap-\(bob.convID(with: alice))-2")?.kind == .gap
        }
        // ...then acked, so the relay lets it go.
        try await waitUntil("given-up envelope is acked") { await relay.inboxCount(bob.routingID) == 0 }
        XCTAssertEqual(bob.incoming(from: alice).filter { $0.kind == .text }.map(\.text), ["one"])

        // The watermark did not jump over the gap on its own, but the next
        // good message decrypts and carries it past the settled position.
        await alice.messages.send(convID: conv, text: "two")
        try await waitUntil("next message decrypts") {
            bob.incoming(from: alice).contains { $0.text == "two" }
        }
        XCTAssertEqual(bob.store.conversation(id: bob.convID(with: alice))?.recvSeqWatermark, 2)
    }

    // MARK: Late arrivals within a gap (persisted stash)

    @MainActor
    func testLateMessageInsideAGapStillDecryptsFromTheStash() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        try await waitUntil("alice connected") { alice.messages.relayState == .connected }

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "first")
        await alice.messages.send(convID: conv, text: "second")
        await alice.messages.send(convID: conv, text: "third")
        try await waitUntil("alice confirmed all three") {
            alice.outgoing(to: bob).count == 3
                && alice.outgoing(to: bob).allSatisfy { reached($0.state, .sent) }
        }

        // Hold "second" (seq 2) back in the relay inbox; bob drains 1 and 3.
        let queued = await relay.inbox.fetchAll(routingID: bob.routingID).sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
        XCTAssertEqual(queued.map { $0.seq ?? 0 }, [1, 2, 3])
        _ = await relay.inbox.ack(routingID: bob.routingID, envelopeIDs: [queued[1].id])
        let remaining = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(remaining, 2)

        bob.start()
        try await waitUntil("bob has first and third") {
            Set(bob.incoming(from: alice).filter { $0.kind == .text }.compactMap(\.text)) == ["first", "third"]
        }
        let bobConv = bob.convID(with: alice)
        // Third arrived through the gap: the watermark stays at 1 and the
        // skipped position's chain is stashed (persisted in gap_chain).
        XCTAssertEqual(bob.store.conversation(id: bobConv)?.recvSeqWatermark, 1)
        XCTAssertEqual(bob.store.loadGapChains(convID: bobConv).keys.sorted(), [2])

        // Now the held-back second arrives late.
        _ = try await relay.inbox.enqueue(routingID: bob.routingID, envelope: queued[1], maxInbox: 100, ttl: 3600)
        try await bob.messages.relayClient?.fetchPage()
        try await waitUntil("late second decrypted from the stash") {
            bob.incoming(from: alice).contains { $0.text == "second" }
        }
        // The watermark caught up over the whole thread and the stash is gone.
        try await waitUntil("watermark caught up to 3") {
            bob.store.conversation(id: bobConv)?.recvSeqWatermark == 3
        }
        XCTAssertTrue(bob.store.loadGapChains(convID: bobConv).isEmpty)
        let threads = bob.incoming(from: alice).filter { $0.kind == .text }.sorted { $0.seq < $1.seq }
        XCTAssertEqual(threads.map(\.text), ["first", "second", "third"])
        XCTAssertEqual(threads.map(\.seq), [1, 2, 3])
    }

    // MARK: Identity handoff

    @MainActor
    func testIdentityHandoffRebindsTheContactAndRestartsTheRatchet() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        await alice.messages.send(convID: alice.convID(with: bob), text: "from the old identity")
        try await waitUntil("bob has the old-identity message") {
            bob.incoming(from: alice).first?.text == "from the old identity"
        }

        // Alice moves to a new identity: the handoff goes out sealed and
        // signed by the OLD identity, through the ordinary outbox.
        let successor = SoftwareIdentity(alias: "Alice")
        let queued = alice.messages.queueIdentityHandoff(to: successor.bundle)
        XCTAssertEqual(queued, 1)
        try await waitUntil("bob rebound the contact to the successor") {
            bob.store.contact(routingID: successor.routingID) != nil
                && bob.store.contact(routingID: alice.routingID) == nil
        }
        let rebound = try XCTUnwrap(bob.store.contact(routingID: successor.routingID))
        XCTAssertEqual(rebound.verifiedAt, 0, "a new key starts unverified")
        XCTAssertEqual(rebound.displayName, "Alice")

        // The thread continues under the new identity: history and a notice
        // stay, the receive ratchet restarts at the new session's zero.
        let conv = try XCTUnwrap(bob.store.conversation(peerRoutingID: successor.routingID))
        XCTAssertEqual(bob.store.conversation(id: conv.id)?.recvSeqWatermark, 0)
        let kinds = bob.allMessages(in: conv.id).map(\.kind)
        XCTAssertTrue(kinds.contains(.text), "history stays")
        XCTAssertTrue(kinds.contains(.system), "a notice explains the move")

        // The successor device (fresh identity, fresh ratchet) writes into the
        // same thread and it decrypts under the new session.
        let aliceNew = makeDevice([relay], home: relay, alias: "Alice", identity: successor)
        aliceNew.addContact(bob)
        aliceNew.start()
        try await waitUntil("successor connected") { aliceNew.messages.relayState == .connected }
        await aliceNew.messages.send(convID: aliceNew.convID(with: bob), text: "from the new identity")
        try await waitUntil("new-identity message lands in the same thread") {
            bob.allMessages(in: conv.id).contains { $0.text == "from the new identity" }
        }
        try await waitUntil("watermark advanced under the new session") {
            bob.store.conversation(id: conv.id)?.recvSeqWatermark == 1
        }
    }

    // MARK: TOFU pin + proof of work

    @MainActor
    func testRelayChallengeIsVerifiedAndPinned() async throws {
        let relay = try makeRelay("https://relay-pin.test", signedChallenge: true)
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        alice.start()
        try await waitUntil("alice connected") { alice.messages.relayState == .connected }

        let client = try XCTUnwrap(alice.messages.relayClient)
        let relayIdentity = try XCTUnwrap(relay.services.identity)
        XCTAssertEqual(client.pinnedRelay, relayIdentity.publicBundle, "pinned on first contact")

        // A different key behind the same host is refused, with no automatic
        // retry: auto-retrying would only re-fail (or re-pin).
        let impostor = try makeRelay("https://relay-pin.test", signedChallenge: true, pins: relay.pins)
        XCTAssertNotEqual(impostor.services.identity?.publicBundle, relayIdentity.publicBundle)
        let second = try XCTUnwrap(devices.first)
        let suspect = RelayClient(
            url: URL(string: "https://relay-pin.test")!,
            keystore: { second.identity.keystore },
            wire: HubWire(hub: impostor.hub),
            http: HubHTTP(services: impostor.services),
            pinStore: relay.pins
        )
        suspect.connect()
        try await waitUntil("suspicious relay halts the client") { suspect.halted }
        if case let .failed(reason) = suspect.state {
            XCTAssertTrue(reason.contains("different identity"), "reason: \(reason)")
        } else {
            XCTFail("expected .failed, got \(suspect.state)")
        }

        // The user's explicit reset forgets the pin and connects again.
        suspect.resetPinAndReconnect()
        try await waitUntil("connects after the pin reset") { suspect.state == .connected }
        XCTAssertEqual(suspect.pinnedRelay, impostor.services.identity?.publicBundle)
        suspect.disconnect()
    }

    @MainActor
    func testProofOfWorkIsSolvedWhenTheRelayDemandsIt() async throws {
        let relay = try makeRelay("https://relay-pow.test", signedChallenge: true) { config in
            config.powDifficulty = 8
        }
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        let bob = makeDevice([relay], home: relay, alias: "Bob")
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await bothConnected(alice, bob)

        await alice.messages.send(convID: alice.convID(with: bob), text: "solved")
        try await waitUntil("mail flows over a PoW-guarded relay") {
            bob.incoming(from: alice).first?.text == "solved"
        }
    }

    // MARK: Auth failure

    @MainActor
    func testBannedIdentitySeesAnHonestFailureInsteadOfAConnectedClient() async throws {
        let relay = try makeRelay("https://relay.test")
        let alice = makeDevice([relay], home: relay, alias: "Alice")
        await relay.blocklist.ban(alice.routingID, reason: "test ban")
        alice.start()
        // The relay rejects the signed hello and closes: the client must
        // report failure, never a live connection.
        try await waitUntil("client reports the refusal") {
            if case let .failed(reason) = alice.messages.relayState { return !reason.isEmpty }
            return false
        }
        XCTAssertNotEqual(alice.messages.relayState, .connected)
    }
}
