import Foundation
import Testing
@testable import PushGateway

/// Token registry round trip, per-identity mapping and pruning
/// (PLAN §8: tokens pruned when APNs reports unregistered).
@Suite struct TokenStoreTests {
    private let dir = TestSupport.tempDir()

    private func makeStore() -> TokenStore {
        TokenStore(dataDir: dir)
    }

    @Test func upsertAndLookup() async throws {
        let store = makeStore()
        try await store.upsert(routingID: String(repeating: "a", count: 64), token: "feedface1111")
        try await store.upsert(routingID: String(repeating: "a", count: 64), token: "feedface2222")
        let tokens = await store.tokens(for: String(repeating: "a", count: 64))
        #expect(tokens == ["feedface1111", "feedface2222"])
    }

    @Test func sameTokenUpsertedTwiceIsNotDuplicated() async throws {
        let store = makeStore()
        let routingID = String(repeating: "b", count: 64)
        try await store.upsert(routingID: routingID, token: "token1")
        try await store.upsert(routingID: routingID, token: "token1")
        #expect(await store.tokens(for: routingID) == ["token1"])
    }

    @Test func identitiesAreIndependent() async throws {
        let store = makeStore()
        try await store.upsert(routingID: String(repeating: "c", count: 64), token: "t1")
        try await store.upsert(routingID: String(repeating: "d", count: 64), token: "t2")
        #expect(await store.tokens(for: String(repeating: "c", count: 64)) == ["t1"])
        #expect(await store.tokens(for: String(repeating: "d", count: 64)) == ["t2"])
    }

    @Test func removeSingleTokenKeepsOthers() async throws {
        let store = makeStore()
        let routingID = String(repeating: "e", count: 64)
        try await store.upsert(routingID: routingID, token: "t1")
        try await store.upsert(routingID: routingID, token: "t2")
        try await store.remove(routingID: routingID, token: "t1")
        #expect(await store.tokens(for: routingID) == ["t2"])
    }

    @Test func removingLastTokenRemovesIdentity() async throws {
        let store = makeStore()
        let routingID = String(repeating: "f", count: 64)
        try await store.upsert(routingID: routingID, token: "t1")
        try await store.remove(routingID: routingID, token: "t1")
        #expect(await store.registeredRoutingIDs().isEmpty)
    }

    @Test func stateSurvivesRestart() async throws {
        let routingID = String(repeating: "9", count: 64)
        let first = makeStore()
        try await first.upsert(routingID: routingID, token: "tok")

        let second = makeStore()
        #expect(await second.tokens(for: routingID) == ["tok"])
        #expect(await second.registeredCount == 1)
    }

    @Test func removeAllClearsIdentity() async throws {
        let store = makeStore()
        let routingID = String(repeating: "7", count: 64)
        try await store.upsert(routingID: routingID, token: "t1")
        try await store.upsert(routingID: routingID, token: "t2")
        try await store.removeAll(routingID: routingID)
        #expect(await store.tokens(for: routingID).isEmpty)
    }

    @Test func pruneStaleRemovesOnlyOldIdentities() async throws {
        let store = makeStore()
        let fresh = String(repeating: "a", count: 64)
        let stale = String(repeating: "b", count: 64)
        let now = Date()
        try await store.upsert(routingID: fresh, token: "t1", at: now)
        try await store.upsert(routingID: stale, token: "t2", at: now.addingTimeInterval(-61 * 86_400))

        let pruned = try await store.pruneStale(olderThan: now.addingTimeInterval(-60 * 86_400))
        #expect(pruned == 1)
        #expect(await store.tokens(for: stale).isEmpty)
        #expect(await store.tokens(for: fresh) == ["t1"])
    }

    @Test func reRegisterRefreshesLastSeenSoSweepKeepsIdentity() async throws {
        let store = makeStore()
        let routingID = String(repeating: "c", count: 64)
        let now = Date()
        // Registered long ago, but refreshed just before the sweep.
        try await store.upsert(routingID: routingID, token: "t1", at: now.addingTimeInterval(-59 * 86_400))
        try await store.upsert(routingID: routingID, token: "t1", at: now)
        try await store.pruneStale(olderThan: now.addingTimeInterval(-60 * 86_400))
        #expect(await store.tokens(for: routingID) == ["t1"])
    }
}
