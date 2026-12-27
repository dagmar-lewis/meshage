import Crypto
import Foundation
import Testing
@testable import RelayCore

/// Blob store: round trip, TTL expiry, size cap, strict UUID validation (no
/// path traversal — PLAN §7 abuse controls), per-uploader quota, and the
/// delete-after-fetch window.
@Suite struct BlobStoreTests {
    private let dir = TestSupport.tempDir()

    private func makeStore(maxPerIdentity: Int = 1_024, deleteAfterFetch: Int = 0) throws -> BlobStore {
        let dataDir = dir
        return try BlobStore(
            database: try RelayDatabase(path: dataDir.appendingPathComponent(RelayDatabase.fileName).path, legacyDataDir: dataDir),
            dataDir: dataDir,
            maxBlobBytesPerIdentity: maxPerIdentity,
            minFreeBytes: 0,
            deleteAfterFetchSeconds: deleteAfterFetch
        )
    }

    @Test func putGetRoundTrip() async throws {
        let store = try makeStore()
        let id = UUID().uuidString.lowercased()
        let payload = Data("encrypted-attachment-bytes".utf8)
        try await store.put(id: id, data: payload, maxBytes: 1024)
        let fetched = try await store.get(id: id, ttlDays: 7)
        #expect(fetched == payload)
    }

    @Test func getUnknownIsNotFound() async throws {
        let store = try makeStore()
        do {
            _ = try await store.get(id: UUID().uuidString.lowercased(), ttlDays: 7)
            Issue.record("expected notFound")
        } catch BlobError.notFound {
            // expected
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func expiredBlobReadsAsNotFound() async throws {
        let store = try makeStore()
        let id = UUID().uuidString.lowercased()
        try await store.put(id: id, data: Data("old".utf8), maxBytes: 1024, at: Date().addingTimeInterval(-8 * 86_400))
        do {
            _ = try await store.get(id: id, ttlDays: 7)
            Issue.record("expected notFound for expired blob")
        } catch BlobError.notFound {
            // expected
        }
    }

    @Test func purgeRemovesOnlyExpiredBlobs() async throws {
        let store = try makeStore()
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
        let store = try makeStore()
        do {
            try await store.put(id: UUID().uuidString.lowercased(), data: Data(repeating: 0, count: 100), maxBytes: 50)
            Issue.record("expected tooLarge")
        } catch BlobError.tooLarge(let size, let limit) {
            #expect(size == 100)
            #expect(limit == 50)
        }
    }

    @Test func invalidIDsRejectedBeforeFilesystem() async throws {
        let store = try makeStore()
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
        let store = try makeStore()
        let id = UUID().uuidString.lowercased()
        try await store.put(id: id, data: Data("v1".utf8), maxBytes: 100, at: Date(timeIntervalSince1970: 0))
        try await store.put(id: id, data: Data("v2-longer".utf8), maxBytes: 100, at: Date())
        #expect(try await store.get(id: id, ttlDays: 7) == Data("v2-longer".utf8))
    }

    @Test func oneIdentityCannotExceedItsQuota() async throws {
        let store = try makeStore(maxPerIdentity: 100)
        let alice = "a" + String(repeating: "0", count: 63)
        try await store.put(id: UUID().uuidString.lowercased(), data: Data(repeating: 1, count: 60), maxBytes: 100, owner: alice)
        do {
            try await store.put(id: UUID().uuidString.lowercased(), data: Data(repeating: 2, count: 60), maxBytes: 100, owner: alice)
            Issue.record("expected quotaExceeded")
        } catch BlobError.quotaExceeded(let limit) {
            #expect(limit == 100)
        }
        // Another identity is unaffected…
        let bob = "b" + String(repeating: "0", count: 63)
        try await store.put(id: UUID().uuidString.lowercased(), data: Data(repeating: 3, count: 60), maxBytes: 100, owner: bob)
        #expect(await store.bytesUsed(owner: alice) == 60)
        #expect(await store.bytesUsed(owner: bob) == 60)
        #expect(await store.totalBytes() == 120)
        // …and overwriting your own blob does not double-count it.
        let reused = UUID().uuidString.lowercased()
        try await store.put(id: reused, data: Data(repeating: 4, count: 30), maxBytes: 100, owner: alice)
        try await store.put(id: reused, data: Data(repeating: 5, count: 30), maxBytes: 100, owner: alice)
        #expect(await store.bytesUsed(owner: alice) == 90)
    }

    @Test func blobIsDeletedAfterTheFetchGracePeriod() async throws {
        let store = try makeStore(deleteAfterFetch: 60)
        let id = UUID().uuidString.lowercased()
        try await store.put(id: id, data: Data("once".utf8), maxBytes: 100)
        #expect(try await store.get(id: id, ttlDays: 7) == Data("once".utf8))

        // Within the grace window it is still there (a retry after a failed
        // local save still works)…
        #expect(try await store.get(id: id, ttlDays: 7) == Data("once".utf8))
        #expect(await store.record(id: id)?.fetchedCount == 2)

        // …and past it the next sweep removes it.
        let removed = await store.purge(before: Date().addingTimeInterval(-7 * 86_400), at: Date().addingTimeInterval(61))
        #expect(removed == 1)
        do {
            _ = try await store.get(id: id, ttlDays: 7)
            Issue.record("expected the fetched blob to be gone")
        } catch BlobError.notFound {
            // expected
        }
    }

    @Test func adoptMovesAStagedFileIntoPlace() async throws {
        let store = try makeStore()
        let id = UUID().uuidString.lowercased()
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("staged-\(UUID().uuidString)")
        try Data("streamed".utf8).write(to: staged)

        try await store.adopt(id: id, staged: staged, size: 8, maxBytes: 100, owner: "o" + String(repeating: "0", count: 63))
        #expect(try await store.get(id: id, ttlDays: 7) == Data("streamed".utf8))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test func legacySidecarsAreImported() async throws {
        let dir = TestSupport.tempDir()
        let blobs = dir.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        try Data("legacy".utf8).write(to: blobs.appendingPathComponent("\(id).blob"))
        let meta = try JSONEncoder().encode(BlobMeta(size: 6, ts: Date()))
        try meta.write(to: blobs.appendingPathComponent("\(id).meta.json"))

        let store = try BlobStore(dataDir: dir)
        #expect(try await store.get(id: id, ttlDays: 7) == Data("legacy".utf8))
    }
}
