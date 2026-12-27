import Foundation
import MeshCore
import XCTest
@testable import Meshage

/// Relay failover, health probe, local search, app-lock state and relay
/// invites — the remaining feature additions.
final class FeatureAdditionsTests: XCTestCase {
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

    // MARK: Relay failover

    /// A contact whose primary relay is unreachable is still reached through
    /// the backup relay advertised on their card.
    @MainActor
    func testSendFallsBackToContactsBackupRelayWhenPrimaryIsDown() async throws {
        let relayA = try makeRelay("https://relay-a.test")
        let relayB = try makeRelay("https://relay-b.test")
        let alice = makeDevice([relayA, relayB], home: relayA, alias: "Alice")
        let bob = makeDevice([relayA, relayB], home: relayB, alias: "Bob")
        // Bob's card names a dead primary and relayB as backup; Alice lives on A.
        bob.addContact(alice, relayURL: relayA.url, relays: [relayA.url])
        alice.addContact(bob, relayURL: "https://dead-primary.test", relays: ["https://dead-primary.test", relayB.url])
        let contact = try XCTUnwrap(alice.store.contact(routingID: bob.routingID))
        XCTAssertEqual(contact.relayURLs, ["https://dead-primary.test", relayB.url])

        alice.start(); bob.start()
        try await waitUntil("both connected") {
            alice.messages.relayState == .connected && bob.messages.relayState == .connected
        }

        let conv = alice.convID(with: bob)
        await alice.messages.send(convID: conv, text: "via backup")
        let sent = try XCTUnwrap(alice.outgoing(to: bob).first)
        try await waitUntil("backup relay confirms alice's message") {
            reached(alice.store.messageState(messageID: sent.id), .sent)
        }
        try await waitUntil("bob receives via relayB") {
            bob.incoming(from: alice).contains { $0.text == "via backup" }
        }
    }

    /// Our own backup relay is connected and pulled from too: mail routed to
    /// it while the primary is dead still lands on this device.
    @MainActor
    func testOwnBackupRelayReceivesMailWhenPrimaryIsDown() async throws {
        let relayB = try makeRelay("https://relay-b.test")
        let alice = makeDevice([relayB], home: relayB, alias: "Alice")
        let bob = makeDevice([relayB], home: relayB, alias: "Bob")
        // Alice's home relay is dead; relayB is her backup.
        alice.store.setSetting(SettingKey.relayURL, "https://dead-home.test")
        let backups = try JSONEncoder().encode([relayB.url])
        alice.store.setSetting(SettingKey.relayBackups, String(data: backups, encoding: .utf8))
        alice.addContact(bob, relayURL: relayB.url, relays: [relayB.url])
        bob.addContact(alice, relayURL: "https://dead-home.test", relays: ["https://dead-home.test", relayB.url])

        alice.start(); bob.start()
        try await waitUntil("alice connected on her backup relay") {
            alice.messages.connectedRelayBaseURLs.contains(relayB.url)
        }
        try await waitUntil("bob connected") { bob.messages.relayState == .connected }

        let conv = bob.convID(with: alice)
        await bob.messages.send(convID: conv, text: "to the backup inbox")
        try await waitUntil("alice receives mail sent to her backup relay") {
            alice.incoming(from: bob).contains { $0.text == "to the backup inbox" }
        }
    }

    // MARK: Health probe

    func testHealthProbeReportsReachableVersionAndLatency() async {
        let result = await RelayHealthProbe.probe(baseURL: URL(string: "https://relay.test")!) { request in
            XCTAssertEqual(request.url?.path, "/health")
            let data = Data(#"{"ok":true,"version":5}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
        guard case let .reachable(version, latencyMs) = result.status else {
            return XCTFail("expected reachable, got \(result.status)")
        }
        XCTAssertEqual(version, 5)
        XCTAssertGreaterThanOrEqual(latencyMs, 0)
        XCTAssertTrue(result.isReachable)
        XCTAssertTrue(result.summary.contains("Reachable"))
    }

    func testHealthProbeReportsHTTPFailureAndTransportErrors() async {
        let unauthorized = await RelayHealthProbe.probe(baseURL: URL(string: "https://relay.test")!) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }
        XCTAssertEqual(unauthorized.status, .unreachable("HTTP 503"))
        XCTAssertFalse(unauthorized.isReachable)

        let refused = await RelayHealthProbe.probe(baseURL: URL(string: "https://relay.test")!) { _ in
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        }
        XCTAssertEqual(refused.status, .unreachable("connection refused"))
    }

    // MARK: Local search

    @MainActor
    func testLocalSearchMatchesMessageTextAndAttachmentNames() throws {
        let store = ChatStore(database: try AppDatabase.inMemory())
        let a = SoftwareIdentityKeystore()
        let contact = try XCTUnwrap(store.addContact(from: ContactCard(pub: a.publicBundle.base64, alias: "Alice")))
        let conv = try XCTUnwrap(store.conversation(peerRoutingID: contact.routingID))
        func insert(_ id: String, kind: Message.Kind, text: String?, attachment: AttachmentMeta? = nil, ts: Double, deleted: Double? = nil) throws {
            let json = attachment.flatMap { (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) } }
            var message = Message(
                id: id, conv: conv.id, senderRoutingID: contact.routingID, seq: 1, ts: ts,
                kind: kind, text: text, attachmentJSON: json, callJSON: nil, direction: "in",
                state: "delivered", receivedAt: ts / 1000, deletedAt: deleted
            )
            message.deletedAt = deleted
            try store.database.dbWriter.write { db in var saved = message; try saved.save(db) }
        }
        try insert("m1", kind: .text, text: "Lunch at the harbor tomorrow?", ts: 1000)
        try insert("m2", kind: .text, text: "HARBOR ferry schedule", ts: 2000)
        try insert("m3", kind: .text, text: "unrelated chatter", ts: 3000)
        try insert("m4", kind: .attachment, text: nil, attachment: AttachmentMeta(blobID: "b1", name: "harbor-map.pdf", mimeType: "application/pdf", size: 10, sha256: "x"), ts: 4000)
        try insert("m5", kind: .text, text: "harbor deleted", ts: 5000, deleted: 6000)

        let hits = store.searchMessages(query: "harbor")
        XCTAssertEqual(Set(hits.map(\.id)), ["m1", "m2", "m4"], "case-insensitive, newest first, deleted excluded")
        XCTAssertEqual(hits.map(\.id), ["m4", "m2", "m1"])
        XCTAssertTrue(store.searchMessages(query: "   ").isEmpty)
        // LIKE wildcards are literal, not patterns.
        XCTAssertTrue(store.searchMessages(query: "%").isEmpty)
        XCTAssertTrue(store.searchMessages(query: "_").isEmpty)
    }

    // MARK: App lock state

    @MainActor
    func testAppLockLocksOnBackgroundOnlyWhenEnabled() throws {
        let store = ChatStore(database: try AppDatabase.inMemory())
        let disabled = AppLockManager(store: store)
        XCTAssertFalse(disabled.isEnabled)
        disabled.lockIfNeeded()
        XCTAssertFalse(disabled.isLocked)

        store.setSetting(SettingKey.appLock, "1")
        let enabled = AppLockManager(store: store)
        XCTAssertTrue(enabled.isEnabled)
        XCTAssertTrue(enabled.isLocked, "launch with App Lock on starts locked")
        enabled.lockIfNeeded()
        XCTAssertTrue(enabled.isLocked)
    }

    // MARK: Relay invite through AddContact parsing

    func testRelayInvitePayloadParsesToURL() throws {
        let payload = CardCodec.relayInvitePayload(for: "https://relay.example.com")
        XCTAssertTrue(payload.hasPrefix("meshage://relay?url="))
        guard case let .relayInvite(url) = try CardCodec.parse(payload) else {
            return XCTFail("expected relay invite")
        }
        XCTAssertEqual(url.absoluteString, "https://relay.example.com")
    }
}
