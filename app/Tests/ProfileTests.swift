import MeshCore
import XCTest
@testable import Meshage

/// Profiles: local bio/alias updates preserve local renames, shared media
/// classification keeps both directions newest-first, and profile payloads
/// travel end-to-end between two devices over a real relay hub.
@MainActor
final class ProfileTests: XCTestCase {
    func testProfileUpdatePreservesCustomAliasAndClearsBio() throws {
        let store = try ChatStore(database: try AppDatabase.inMemory())
        let peer = SoftwareIdentityKeystore()
        let contact = try XCTUnwrap(store.addContact(from: ContactCard(
            pub: peer.publicBundle.base64,
            alias: "Alice",
            bio: "Original bio"
        )))
        XCTAssertEqual(contact.bio, "Original bio")
        XCTAssertEqual(contact.alias, "Alice")

        store.renameContact(routingID: contact.routingID, to: "My Alice")
        store.updateProfile(routingID: contact.routingID, alias: "Alice 2", bio: "  New bio  ")
        let renamed = try XCTUnwrap(store.contact(routingID: contact.routingID))
        XCTAssertEqual(renamed.alias, "Alice 2")
        XCTAssertEqual(renamed.customAlias, "My Alice")
        XCTAssertEqual(renamed.displayName, "My Alice")
        XCTAssertEqual(renamed.bio, "New bio")

        // Empty bio clears; nil alias leaves alias unchanged.
        store.updateProfile(routingID: contact.routingID, alias: nil, bio: "  ")
        let cleared = try XCTUnwrap(store.contact(routingID: contact.routingID))
        XCTAssertNil(cleared.bio)
        XCTAssertEqual(cleared.alias, "Alice 2")
    }

    func testSharedMediaIncludesSentAndReceivedNewestFirst() throws {
        func attachment(_ id: String, kind: String, name: String, direction: String, ts: Double, deletedAt: Double? = nil) throws -> Message {
            let meta = AttachmentMeta(blobID: id, name: name, mimeType: kind, size: 100, sha256: String(repeating: "0", count: 64))
            let json = String(data: try JSONEncoder().encode(meta), encoding: .utf8)!
            return Message(
                id: "msg-\(id)", conv: "conv", senderRoutingID: "peer", seq: 1, ts: ts,
                kind: .attachment, text: nil, attachmentJSON: json, callJSON: nil,
                direction: direction, state: "delivered", receivedAt: ts / 1000, deletedAt: deletedAt
            )
        }
        let messages = [
            try attachment("photo-old", kind: "image/jpeg", name: "old.jpg", direction: "out", ts: 1_000),
            try attachment("video", kind: "video/mp4", name: "clip.mp4", direction: "in", ts: 3_000),
            try attachment("file", kind: "application/pdf", name: "doc.pdf", direction: "out", ts: 2_000),
            try attachment("voice", kind: "audio/mp4", name: "note.m4a", direction: "in", ts: 4_000),
            try attachment("photo-deleted", kind: "image/jpeg", name: "gone.jpg", direction: "out", ts: 5_000, deletedAt: 6_000),
        ]
        let items = ProfileMediaItem.items(from: messages)
        XCTAssertEqual(items.map(\.meta.name), ["note.m4a", "clip.mp4", "doc.pdf", "old.jpg"])
        XCTAssertEqual(items.first(where: { $0.meta.name == "clip.mp4" })?.kind, .video)
        XCTAssertEqual(items.first(where: { $0.meta.name == "clip.mp4" })?.isOutgoing, false)
        XCTAssertEqual(items.first(where: { $0.meta.name == "note.m4a" })?.category, .voice)
        XCTAssertEqual(items.first(where: { $0.meta.name == "doc.pdf" })?.category, .files)
        XCTAssertEqual(items.first(where: { $0.meta.name == "old.jpg" })?.category, .media)
        XCTAssertNil(items.first(where: { $0.meta.name == "gone.jpg" }))
    }

    func testProfileUpdateReachesContactEndToEnd() async throws {
        let relay = try InProcessRelay(url: "https://profile.test")
        let alice = TestDevice(relays: [relay], home: relay, alias: "Alice")
        let bob = TestDevice(relays: [relay], home: relay, alias: "Bob")
        defer {
            alice.messages.stopRelay()
            bob.messages.stopRelay()
            relay.cleanup()
        }
        alice.addContact(bob)
        bob.addContact(alice)
        alice.start()
        bob.start()
        try await waitUntil("both connected") {
            alice.messages.relayState == .connected && bob.messages.relayState == .connected
        }

        alice.identity.alias = "Alice Updated"
        alice.identity.bio = "Tea and maps"
        let shared = await alice.messages.publishProfile()
        XCTAssertEqual(shared, 1, "profile should be shared with contacts advertising profile-1")

        try await waitUntil("bob sees Alice's profile update") {
            let contact = bob.store.contact(routingID: alice.routingID)
            return contact?.alias == "Alice Updated" && contact?.bio == "Tea and maps"
        }
        // A local rename on Bob's side still wins for display.
        bob.store.renameContact(routingID: alice.routingID, to: "Ali")
        alice.identity.bio = "Updated again"
        _ = await alice.messages.publishProfile()
        try await waitUntil("bio updates while local rename stays") {
            let contact = bob.store.contact(routingID: alice.routingID)
            return contact?.bio == "Updated again" && contact?.displayName == "Ali"
        }
    }
}
