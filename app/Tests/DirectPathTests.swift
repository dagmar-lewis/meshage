import MeshCore
import RelayCore
import XCTest
@testable import Meshage

/// The direct path through real `MessageService` stacks over in-memory pipes:
/// session reuse, ack-verified "sent", relay fallback, the relay-first fast
/// path, warm-dial cooldown, stale-session recovery.
final class DirectPathTests: XCTestCase {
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

    /// Alice + Bob on one in-process relay, alice's contact carrying a LAN
    /// endpoint so the dialer has something to try.
    @MainActor
    private func makePair(timeout: Duration = .milliseconds(400)) async throws -> (alice: TestDevice, bob: TestDevice, relay: InProcessRelay, connector: PipeConnector) {
        let relay = try InProcessRelay(url: "https://relay.test")
        relays.append(relay)
        let connector = PipeConnector()
        let alice = TestDevice(relays: [relay], home: relay, alias: "Alice", connector: connector, directAckTimeout: timeout)
        let bob = TestDevice(relays: [relay], home: relay, alias: "Bob")
        devices.append(alice)
        devices.append(bob)
        alice.addContact(bob, endpoints: [Endpoint(kind: .lan, host: "10.0.0.5", port: 47_474)])
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await waitUntil("both connected") {
            alice.messages.relayState == .connected && bob.messages.relayState == .connected
        }
        return (alice, bob, relay, connector)
    }

    /// Bob's listener side of one pipe: handshake, then serve receives.
    @MainActor
    private func serveListener(_ bob: TestDevice, on bSide: PipeTransport, forRoutingID routingID: String) -> Task<Void, Never> {
        Task { @MainActor in
            let peer = PeerSession(transport: bSide, expectedFingerprint: nil)
            guard (try? await peer.handshakeListener(myBundle: bob.identity.bundle, keystore: bob.identity.keystore)) != nil else { return }
            bob.messages.registerDirectSession(routingID: routingID, transport: bSide)
        }
    }

    /// Warm a direct session the way opening the thread does, and wait for it.
    @MainActor
    private func warmDirectSession(_ alice: TestDevice, with bob: TestDevice) async throws {
        alice.messages.warmDirectSession(convID: alice.convID(with: bob))
        try await waitUntil("direct session is live") {
            alice.messages.directSessionRoutes.contains(bob.routingID)
        }
    }

    // MARK: Live session

    @MainActor
    func testDirectSessionIsReusedAndAckMarksSentWithoutTouchingTheRelay() async throws {
        let (alice, bob, relay, connector) = try await makePair()

        let (aSide, bSide) = PipeTransport.pair()
        connector.enqueue(aSide)
        let listener = serveListener(bob, on: bSide, forRoutingID: alice.routingID)
        try await Task.sleep(for: .milliseconds(30))

        // Opening the thread warms the session; the send then uses it.
        try await warmDirectSession(alice, with: bob)
        XCTAssertEqual(connector.dialCount, 1)

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "direct one")
        try await waitUntil("bob has the first message") { bob.incoming(from: alice).first?.text == "direct one" }
        try await waitUntil("alice sees it acked") {
            reached(alice.outgoing(to: bob).first?.state, .sent)
        }
        let inboxAfterFirst = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(inboxAfterFirst, 0, "the peer ack settled it; the relay was never needed")

        // Second send reuses the live session: no second dial.
        await alice.messages.send(convID: conv, text: "direct two")
        try await waitUntil("bob has the second message") { bob.incoming(from: alice).count == 2 }
        XCTAssertEqual(connector.dialCount, 1, "session reused, not re-dialed")
        XCTAssertEqual(aSide.sent.filter { $0.type == .msg }.count, 2)

        // Sealed delivered receipts come back over the same link.
        try await waitUntil("both messages read as delivered") {
            alice.outgoing(to: bob).allSatisfy { reached($0.state, .delivered) }
        }
        let inbox = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(inbox, 0)
        await listener.value
    }

    @MainActor
    func testDirectWriteWithoutAckFallsBackToTheRelay() async throws {
        let (alice, bob, relay, connector) = try await makePair(timeout: .milliseconds(150))

        let (aSide, bSide) = PipeTransport.pair()
        bSide.dropAcks = true // the peer is there but never acks over the link
        connector.enqueue(aSide)
        let listener = serveListener(bob, on: bSide, forRoutingID: alice.routingID)
        try await Task.sleep(for: .milliseconds(30))
        try await warmDirectSession(alice, with: bob)

        await alice.messages.send(convID: alice.convID(with: bob), text: "no ack here")
        // The direct write landed...
        try await waitUntil("bob got the direct copy") {
            bob.incoming(from: alice).first?.text == "no ack here"
        }
        // ...but with no ack the client must NOT call it sent on the socket
        // write: it falls back to the relay, whose confirmation settles it.
        try await waitUntil("the relay fallback confirmed the message") {
            reached(alice.outgoing(to: bob).first?.state, .sent)
        }
        XCTAssertEqual(aSide.sent.filter { $0.type == .msg }.count, 1, "one direct write, then the relay copy")
        // Bob's dedupe: the relay copy of the same envelope id adds no row.
        try await waitUntil("relay copy acked and inbox drained") { await relay.inboxCount(bob.routingID) == 0 }
        XCTAssertEqual(bob.incoming(from: alice).filter { $0.text == "no ack here" }.count, 1)
        await listener.value
    }

    // MARK: Relay-first fast path

    @MainActor
    func testSendWithoutASessionGoesStraightToTheRelayAndWarmsInBackground() async throws {
        // Nothing to dial (the connector has no transport) — a send must not
        // wait on the dialer: it goes to the relay at once, and a background
        // warm-up dial is kicked off (and fails quietly).
        let (alice, bob, _, connector) = try await makePair()
        await alice.messages.send(convID: alice.convID(with: bob), text: "relay first")
        try await waitUntil("bob has it via the relay") {
            bob.incoming(from: alice).first?.text == "relay first"
        }
        XCTAssertTrue(alice.messages.directSessionRoutes.isEmpty, "no direct session was involved")
        try await waitUntil("a background warm-up dial was attempted") { connector.dialCount == 1 }
    }

    @MainActor
    func testFailedWarmDialCoolsDown() async throws {
        let (alice, bob, _, connector) = try await makePair()

        // Warm once with nothing to connect to: the dial fails.
        alice.messages.warmDirectSession(convID: alice.convID(with: bob))
        try await waitUntil("the dial was attempted") { connector.dialCount == 1 }
        try await Task.sleep(for: .milliseconds(80))

        // A second warm-up within the cooldown does not dial again.
        alice.messages.warmDirectSession(convID: alice.convID(with: bob))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(connector.dialCount, 1, "failed dial is not retried within the cooldown")
    }

    // MARK: Attachments over the direct link

    @MainActor
    func testAttachmentTravelsAsChunksOverTheDirectLinkWithoutAnyRelayBlob() async throws {
        let (alice, bob, relay, connector) = try await makePair()
        let (aSide, bSide) = PipeTransport.pair()
        connector.enqueue(aSide)
        let listener = serveListener(bob, on: bSide, forRoutingID: alice.routingID)
        try await Task.sleep(for: .milliseconds(30))
        try await warmDirectSession(alice, with: bob)

        // Larger than one chunk: several chunk envelopes right behind the announcement.
        let bytes = Data((0..<(ChatProtocol.chunkSize + 4_096)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 11) })
        await alice.messages.sendAttachment(
            convID: alice.convID(with: bob), data: bytes, name: "big.bin", mimeType: "application/octet-stream"
        )
        try await waitUntil("bob has the announcement") { bob.incoming(from: alice).first?.kind == .attachment }
        let meta = try XCTUnwrap(bob.incoming(from: alice).first?.attachmentMeta)
        try await waitUntil("chunks assembled, verified and decrypted") {
            bob.messages.blob.downloaded.contains(meta.blobID)
        }
        let url = BlobService.localURL(for: meta.blobID)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let storedOnRelay = await relay.blobs.totalBytes()
        XCTAssertEqual(storedOnRelay, 0, "an acked direct announcement keeps the bytes off the relay")
        let inbox = await relay.inboxCount(bob.routingID)
        XCTAssertEqual(inbox, 0)
        try? FileManager.default.removeItem(at: url)
        await listener.value
    }

    @MainActor
    func testAttachmentFallsBackToTheRelayBlobWhenTheDirectLinkDoesNotAck() async throws {
        let (alice, bob, relay, connector) = try await makePair(timeout: .milliseconds(150))
        let (aSide, bSide) = PipeTransport.pair()
        bSide.dropAcks = true
        connector.enqueue(aSide)
        let listener = serveListener(bob, on: bSide, forRoutingID: alice.routingID)
        try await Task.sleep(for: .milliseconds(30))
        try await warmDirectSession(alice, with: bob)

        let bytes = Data("relay blob fallback".utf8)
        await alice.messages.sendAttachment(
            convID: alice.convID(with: bob), data: bytes, name: "note.txt", mimeType: "text/plain"
        )
        try await waitUntil("bob has the announcement") {
            bob.incoming(from: alice).first?.attachmentMeta != nil
        }
        let meta = try XCTUnwrap(bob.incoming(from: alice).first?.attachmentMeta)
        // The direct announcement was never acked, so the bytes went to the
        // relay and bob's normal fetch path finds them there.
        let storedOnRelay = await relay.blobs.totalBytes()
        XCTAssertGreaterThan(storedOnRelay, 0)
        let url = await bob.messages.blob.fetchAndStore(meta, peer: alice.identity.bundle)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(url)), bytes)
        try? FileManager.default.removeItem(at: try XCTUnwrap(url))
        _ = listener
    }

    // MARK: Recovery

    @MainActor
    func testStaleDirectSessionIsDroppedAndAFreshDialReplacesIt() async throws {
        let (alice, bob, _, connector) = try await makePair()

        let (aSide, bSide) = PipeTransport.pair()
        connector.enqueue(aSide)
        let firstListener = serveListener(bob, on: bSide, forRoutingID: alice.routingID)
        try await Task.sleep(for: .milliseconds(30))
        try await warmDirectSession(alice, with: bob)

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "before the link died")
        try await waitUntil("first message arrived") { bob.incoming(from: alice).count == 1 }
        XCTAssertEqual(connector.dialCount, 1)

        // The link dies without a goodbye: bob's side closes.
        await bSide.close()
        try await waitUntil("alice noticed the session dropped") {
            !alice.messages.directSessionRoutes.contains(bob.routingID)
        }

        // Next send cannot use the dead session: it goes via the relay at
        // once, and the background warm-up dial replaces the link for the
        // message after that.
        let (aSide2, bSide2) = PipeTransport.pair()
        connector.enqueue(aSide2)
        let secondListener = serveListener(bob, on: bSide2, forRoutingID: alice.routingID)
        await alice.messages.send(convID: conv, text: "after the drop")
        try await waitUntil("message arrived via the relay") {
            bob.incoming(from: alice).contains { $0.text == "after the drop" }
        }
        try await waitUntil("a fresh direct session was dialed in the background") {
            alice.messages.directSessionRoutes.contains(bob.routingID)
        }
        XCTAssertEqual(connector.dialCount, 2, "a fresh dial replaced the dead session")

        await alice.messages.send(convID: conv, text: "and direct again")
        try await waitUntil("third message arrived over the new link") {
            bob.incoming(from: alice).contains { $0.text == "and direct again" }
        }
        XCTAssertEqual(aSide2.sent.filter { $0.type == .msg }.count, 1, "the third message took the new direct link")
        _ = firstListener
        _ = secondListener
    }
}
