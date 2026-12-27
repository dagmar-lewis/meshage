import Crypto
import Foundation
import MeshCore
import Testing
@testable import RelayCore

/// Inbox round trip through the SQLite-backed store (PLAN §7 storage model):
/// queue → fetch (stays queued) → ack (deleted), quota enforcement, expiry,
/// cursor paging, and persistence across store restarts.
@Suite struct InboxStoreTests {
    private let dir = TestSupport.tempDir()

    private func makeStore() throws -> InboxStore {
        try InboxStore(dataDir: dir)
    }

    private func envelope(_ sender: SoftwareIdentityKeystore, id: String = UUID().uuidString) -> Envelope {
        var env = Envelope(type: .msg, id: id, sender: sender.publicBundle.base64, body: Data("ct".utf8))
        try? env.sign(with: sender)
        return env
    }

    @Test func enqueueFetchAckRoundTrip() async throws {
        let store = try makeStore()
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
        let store = try makeStore()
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

    @Test func dropOldestEviction() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "b2" + String(repeating: "0", count: 62)

        var ids: [String] = []
        for n in 1...3 {
            let env = envelope(alice)
            ids.append(env.id)
            try await store.enqueue(routingID: routingID, envelope: env, maxInbox: 2, eviction: .dropOldest)
        }
        // The oldest gave way; the newest two are queued.
        #expect(await store.count(routingID: routingID) == 2)
        #expect(await store.fetchAll(routingID: routingID).map(\.id) == [ids[1], ids[2]])
    }

    @Test func retryIsIdempotent() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "b3" + String(repeating: "0", count: 62)
        let env = envelope(alice)

        #expect(try await store.enqueue(routingID: routingID, envelope: env, maxInbox: 10))
        #expect(try await store.enqueue(routingID: routingID, envelope: env, maxInbox: 10) == false)
        #expect(await store.count(routingID: routingID) == 1)
    }

    @Test func purgeRemovesOnlyExpiredEnvelopes() async throws {
        let store = try makeStore()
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

    @Test func eachRowKeepsItsOwnExpiry() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "c2" + String(repeating: "0", count: 62)
        let now = Date()
        // A call offer with a 60 s lifetime, enqueued two minutes ago.
        try await store.enqueue(routingID: routingID, envelope: TestSupport.signedEnvelope(from: alice, type: .call, body: Data("offer".utf8)), maxInbox: 10, at: now.addingTimeInterval(-120), ttl: 60)
        // A message with the default lifetime, enqueued at the same time.
        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10, at: now.addingTimeInterval(-120))

        // Expired rows are invisible to count/fetch without waiting for a sweep.
        #expect(await store.count(routingID: routingID) == 1)
        #expect(await store.fetchAll(routingID: routingID).map(\.type) == [.msg])
        #expect(await store.pendingKind(routingID: routingID) == .alert)
        // The TTL sweep physically removes the expired row and nothing else.
        #expect(await store.purge(before: now.addingTimeInterval(-7 * 86_400)) == 1)
        #expect(await store.count(routingID: routingID) == 1)
    }

    @Test func pendingKindIsVoIPWhileACallIsWaiting() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "c3" + String(repeating: "0", count: 61)
        try await store.enqueue(routingID: routingID, envelope: TestSupport.signedEnvelope(from: alice, type: .call, body: Data("offer".utf8)), maxInbox: 10, ttl: 120)
        #expect(await store.pendingKind(routingID: routingID) == .voip)
    }

    @Test func cursorPagesNeverRepeatARow() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let routingID = "c4" + String(repeating: "0", count: 61)
        var ids: [String] = []
        for n in 1...7 {
            let env = envelope(alice)
            ids.append(env.id)
            try await store.enqueue(routingID: routingID, envelope: env, maxInbox: 10)
        }

        var seen: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let page = try await store.fetchPage(routingID: routingID, limit: 3, cursor: cursor)
            seen += page.envelopes.map(\.id)
            cursor = page.nextCursor
            pages += 1
            #expect(pages < 10)
        } while cursor != nil

        #expect(seen == ids)
        // Still queued: paging is not acking.
        #expect(await store.count(routingID: routingID) == 7)
    }

    @Test func deletingFromSendersFreesTheirSlots() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        let routingID = "c5" + String(repeating: "0", count: 61)
        try await store.enqueue(routingID: routingID, envelope: envelope(alice), maxInbox: 10)
        for _ in 0..<4 {
            try await store.enqueue(routingID: routingID, envelope: envelope(mallory), maxInbox: 10)
        }
        let removed = await store.deleteFrom(recipient: routingID, senders: [Fingerprint.routingID(for: mallory.publicBundle)])
        #expect(removed == 4)
        #expect(await store.count(routingID: routingID) == 1)
    }

    @Test func stateSurvivesStoreRestart() async throws {
        let alice = SoftwareIdentityKeystore()
        let routingID = "e" + String(repeating: "0", count: 63)
        let env = envelope(alice)

        let first = try makeStore()
        try await first.enqueue(routingID: routingID, envelope: env, maxInbox: 10)

        let second = try makeStore()
        let fetched = await second.fetchAll(routingID: routingID)
        #expect(fetched == [env])
    }

    @Test func depthsRankTheBusiestInboxes() async throws {
        let store = try makeStore()
        let alice = SoftwareIdentityKeystore()
        let busy = "1" + String(repeating: "0", count: 63)
        let quiet = "2" + String(repeating: "0", count: 63)
        for _ in 0..<3 { try await store.enqueue(routingID: busy, envelope: envelope(alice), maxInbox: 10) }
        try await store.enqueue(routingID: quiet, envelope: envelope(alice), maxInbox: 10)

        let depths = await store.depths(limit: 10)
        #expect(depths.first?.routingID == busy && depths.first?.count == 3)
        #expect(await store.totalDepth() == 4)
    }
}

/// One-time import of the pre-SQLite file stores (a relay upgraded in place).
@Suite struct LegacyImportTests {
    @Test func legacyInboxFilesBecomeRows() async throws {
        let dir = TestSupport.tempDir()
        let alice = SoftwareIdentityKeystore()
        let routingID = "f" + String(repeating: "0", count: 63)
        let inboxDir = dir.appendingPathComponent("inboxes").appendingPathComponent(routingID)
        try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        let stale = try TestSupport.signedEnvelope(from: alice, type: .msg, body: Data("stale".utf8))
        let recent = try TestSupport.signedEnvelope(from: alice, type: .msg, body: Data("recent".utf8))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func stamp(_ date: Date) -> String { formatter.string(from: date) }
        // One past its TTL (which the old relay would have swept any minute),
        // one fresh, and one corrupt file that must not wedge the import.
        try stale.encoded().write(to: inboxDir.appendingPathComponent("\(stamp(Date().addingTimeInterval(-8 * 86_400)))-\(UUID().uuidString).envelope"))
        try recent.encoded().write(to: inboxDir.appendingPathComponent("\(stamp(Date()))-\(UUID().uuidString).envelope"))
        try Data("not-json".utf8).write(to: inboxDir.appendingPathComponent("\(stamp(Date()))-\(UUID().uuidString).envelope"))

        let store = try InboxStore(dataDir: dir)
        // The fresh one arrived; the stale one came in already expired.
        #expect(await store.fetchAll(routingID: routingID).map(\.id) == [recent.id])
        #expect(await store.count(routingID: routingID) == 1)

        // Files are consumed by the import: opening again imports nothing more.
        let again = try InboxStore(dataDir: dir)
        #expect(await again.count(routingID: routingID) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: inboxDir.path).filter { $0.hasSuffix(".envelope") }.isEmpty)

        // The old timestamp was preserved, so the first TTL sweep takes the stale row.
        #expect(await again.purge(before: Date().addingTimeInterval(-7 * 86_400)) == 1)
        #expect(await again.fetchAll(routingID: routingID).map(\.id) == [recent.id])
    }

    @Test func corruptRowsAreDroppedOnRead() async throws {
        let dir = TestSupport.tempDir()
        let store = try InboxStore(dataDir: dir)
        let alice = SoftwareIdentityKeystore()
        let routingID = "9" + String(repeating: "0", count: 63)
        let good = try TestSupport.signedEnvelope(from: alice, type: .msg, body: Data("good".utf8))
        try await store.enqueue(routingID: routingID, envelope: good, maxInbox: 10)

        // Poke a garbage row in next to it, the way a bad write would.
        let db = try RelayDatabase(path: dir.appendingPathComponent(RelayDatabase.fileName).path)
        try await db.run("""
            INSERT INTO inbox(recipient, envelope_id, sender, type, sender_ts, enqueued_at, expires_at, payload)
            VALUES(?, 'garbage-row', '', 'msg', 0, 0, 99999999999999, ?)
            """, [.text(routingID), .blob(Data("not an envelope".utf8))])

        let fetched = await store.fetchAll(routingID: routingID)
        #expect(fetched.map(\.id) == [good.id])
        // The garbage row was swept on that read.
        #expect(await store.count(routingID: routingID) == 1)
    }
}
