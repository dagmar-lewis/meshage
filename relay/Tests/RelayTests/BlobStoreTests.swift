import Foundation
import Testing
@testable import Relay

/// Blob store round trip, TTL expiry, size cap and strict UUID validation
/// (no path traversal — PLAN §7 abuse controls).
@Suite struct BlobStoreTests {
    private let dir = TestSupport.tempDir()

    private func makeStore() -> BlobStore {
        BlobStore(dataDir: dir)
    }

    @Test func putGetRoundTrip() async throws {
        let store = makeStore()
        let id = UUID().uuidString.lowercased()
        let payload = Data("encrypted-attachment-bytes".utf8)
        try await store.put(id: id, data: payload, maxBytes: 1024)
        let fetched = try await store.get(id: id, ttlDays: 7)
        #expect(fetched == payload)
    }

    @Test func getUnknownIsNotFound() async {
        let store = makeStore()
        let id = UUID().uuidString.lowercased()
        do {
            _ = try await store.get(id: id, ttlDays: 7)
            Issue.record("expected notFound")
        } catch BlobError.notFound {
            // expected
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func expiredBlobReadsAsNotFound() async throws {
        let store = makeStore()
        let id = UUID().uuidString.lowercased()
        let backdated = Date().addingTimeInterval(-8 * 86_400)
        try await store.put(id: id, data: Data("old".utf8), maxBytes: 1024, at: backdated)
        do {
            _ = try await store.get(id: id, ttlDays: 7)
            Issue.record("expected notFound for expired blob")
        } catch BlobError.notFound {
            // expected
        }
    }

    @Test func purgeRemovesOnlyExpiredBlobs() async throws {
        let store = makeStore()
        let oldID = UUID().uuidString.lowercased()
        let newID = UUID().uuidString.lowercased()
        try await store.put(id: oldID, data: Data("old".utf8), maxBytes: 1024, at: Date().addingTimeInterval(-8 * 86_400))
        try await store.put(id: newID, data: Data("new".utf8), maxBytes: 1024)

        let removed = await store.purge(before: Date().addingTimeInterval(-7 * 86_400))
        #expect(removed == 1)
        #expect(try await store.get(id: newID, ttlDays: 7) == Data("new".utf8))
        do {
            _ = try await store.get(id: oldID, ttlDays: 7)
            Issue.record("expected old blob purged")
        } catch BlobError.notFound {
            // expected
        }
    }

    @Test func oversizedBodyRejected() async throws {
        let store = makeStore()
        let id = UUID().uuidString.lowercased()
        do {
            try await store.put(id: id, data: Data(repeating: 0, count: 100), maxBytes: 50)
            Issue.record("expected tooLarge")
        } catch BlobError.tooLarge(let size, let limit) {
            #expect(size == 100)
            #expect(limit == 50)
        }
    }

    @Test func invalidIDsRejectedBeforeFilesystem() async throws {
        let store = makeStore()
        for bad in ["../etc/passwd", "foo/bar", "..", "abc", UUID().uuidString.uppercased(), "{\(UUID().uuidString.lowercased())}", ""] {
            do {
                try await store.put(id: bad, data: Data("x".utf8), maxBytes: 10)
                Issue.record("expected invalidID for '\(bad)'")
            } catch BlobError.invalidID {
                // expected
            }
            do {
                _ = try await store.get(id: bad, ttlDays: 7)
                Issue.record("expected invalidID for '\(bad)'")
            } catch BlobError.invalidID {
                // expected
            }
        }
    }

    @Test func overwriteRefreshesBlobAndMeta() async throws {
        let store = makeStore()
        let id = UUID().uuidString.lowercased()
        try await store.put(id: id, data: Data("v1".utf8), maxBytes: 100, at: Date(timeIntervalSince1970: 0))
        try await store.put(id: id, data: Data("v2-longer".utf8), maxBytes: 100, at: Date())
        #expect(try await store.get(id: id, ttlDays: 7) == Data("v2-longer".utf8))
    }
}
