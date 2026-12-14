import ChatCore
import Foundation
import Testing
@testable import Relay

/// Inbox round trip through the file-backed actor (PLAN §7 storage model):
/// queue → fetch (stays queued) → ack (deleted), quota enforcement, TTL purge,
/// and persistence across store restarts.
@Suite struct InboxStoreTests {
    private let dir = TestSupport.tempDir()

    private func makeStore() -> InboxStore {
        InboxStore(dataDir: dir)
    }

    private func envelope(_ sender: SoftwareIdentityKeystore, id: String = UUID().uuidString) -> Envelope {
        var env = Envelope(type: .msg, id: id, sender: sender.publicBundle.base64, body: Data("ct".utf8))
        try? env.sign(with: sender)
        return env
    }

    @Test func enqueueFetchAckRoundTrip() async throws {
        let store = makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "a" + String(repeating: "0", count: 63)

        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10)
        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10)
        #expect(await store.count(routingID: routingID) == 2)

        // Fetch returns everything, in order, and leaves it queued.
        let fetched = await store.fetchAll(routingID: routingID)
        #expect(fetched.count == 2)
        #expect(await store.count(routingID: routingID) == 2)

        // Ack deletes exactly the acked envelope.
        let acked = await store.ack(routingID: routingID, envelopeID: fetched[0].id)
        #expect(acked)
        #expect(await store.count(routingID: routingID) == 1)
        let remaining = await store.fetchAll(routingID: routingID)
        #expect(remaining.map(\.id) == [fetched[1].id])

        // Unknown id acks nothing.
        #expect(!(await store.ack(routingID: routingID, envelopeID: "nope")))
    }

    @Test func quotaEnforcement() async throws {
        let store = makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "b" + String(repeating: "0", count: 63)

        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 2)
        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 2)
        do {
            try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 2)
            Issue.record("expected quota error")
        } catch InboxError.quotaExceeded {
            // expected
        }
        #expect(await store.count(routingID: routingID) == 2)
    }

    @Test func purgeRemovesOnlyExpiredEnvelopes() async throws {
        let store = makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "c" + String(repeating: "0", count: 63)
        let now = Date()
        let old = now.addingTimeInterval(-8 * 86_400) // beyond a 7-day TTL

        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10, at: old)
        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10, at: now)

        let removed = await store.purge(before: now.addingTimeInterval(-7 * 86_400))
        #expect(removed == 1)
        let remaining = await store.fetchAll(routingID: routingID)
        #expect(remaining.count == 1)
    }

    @Test func purgeSweepsUnloadedInboxesFromDisk() async throws {
        // Queue via one store instance, purge via a fresh instance that has
        // never touched the inbox — exercises the on-disk sweep path.
        let alice = SoftwareIdentityKeystore()
        let routingID = "d" + String(repeating: "0", count: 63)
        let old = Date().addingTimeInterval(-30 * 86_400)

        let writer = makeStore()
        try await writer.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10, at: old)

        let sweeper = makeStore()
        let removed = await sweeper.purge(before: Date().addingTimeInterval(-7 * 86_400))
        #expect(removed == 1)
    }

    @Test func stateSurvivesStoreRestart() async throws {
        let alice = SoftwareIdentityKeystore()
        let routingID = "e" + String(repeating: "0", count: 63)
        let env = envelope(alice)

        let first = makeStore()
        try await first.enqueue(routingID: routingID, envelope: env, maxInbox: 10)

        let second = makeStore()
        let fetched = await second.fetchAll(routingID: routingID)
        #expect(fetched == [env])
    }

    @Test func corruptFilesAreDroppedOnLoad() async throws {
        let routingID = "f" + String(repeating: "0", count: 63)
        try RegistrationStore.ensureDir(dir.appendingPathComponent("inboxes", isDirectory: true).appendingPathComponent(routingID, isDirectory: true))
        let inboxDir = dir.appendingPathComponent("inboxes").appendingPathComponent(routingID)
        try Data("not-json".utf8).write(to: inboxDir.appendingPathComponent("2026-01-01T00:00:00.000Z-\(UUID().uuidString).envelope"))

        let store = makeStore()
        #expect(await store.count(routingID: routingID) == 0)
    }
}
