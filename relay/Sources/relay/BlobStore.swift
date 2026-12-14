import Foundation

/// Blob metadata sidecar (`<uuid>.meta.json`).
struct BlobMeta: Codable, Sendable, Equatable {
    /// Byte size of the blob.
    var size: Int
    /// Upload timestamp — drives TTL cleanup.
    var ts: Date
}

enum BlobError: Error, Equatable {
    case invalidID(String)
    case tooLarge(size: Int, limit: Int)
    case notFound
}

/// Attachment blob store (PLAN §5/§7): `<dataDir>/blobs/<uuid>.blob` with a
/// `.meta.json` sidecar (size, timestamp). Content is opaque encrypted bytes
/// (client-side encryption; the relay never sees plaintext).
actor BlobStore {
    private let root: URL

    init(dataDir: URL) {
        root = dataDir.appendingPathComponent("blobs", isDirectory: true)
    }

    /// Strict blob-ID check: canonical lowercase UUID only. This rejects path
    /// traversal outright — ids containing `/`, `..`, braces or uppercase are
    /// refused before any filesystem access.
    static func isValidID(_ id: String) -> Bool {
        guard id.count == 36, id == id.lowercased() else { return false }
        return UUID(uuidString: id) != nil
    }

    // MARK: Operations

    /// Store (or overwrite) a blob. Throws on invalid ids or oversized bodies.
    func put(id: String, data: Data, maxBytes: Int, at now: Date = Date()) throws {
        guard Self.isValidID(id) else { throw BlobError.invalidID(id) }
        guard data.count <= maxBytes else {
            throw BlobError.tooLarge(size: data.count, limit: maxBytes)
        }
        try RegistrationStore.ensureDir(root)
        try data.write(to: blobURL(id), options: .atomic)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let meta = try encoder.encode(BlobMeta(size: data.count, ts: now))
        try meta.write(to: metaURL(id), options: .atomic)
    }

    /// Read a blob. Expired blobs (older than `ttlDays`) read as not-found.
    func get(id: String, ttlDays: Int, at now: Date = Date()) throws -> Data {
        guard Self.isValidID(id) else { throw BlobError.invalidID(id) }
        let fm = FileManager.default
        guard let metaData = fm.contents(atPath: metaURL(id).path),
              let meta = try? JSONDecoder().decode(BlobMeta.self, from: metaData),
              meta.ts.addingTimeInterval(Double(ttlDays) * 86_400) > now,
              let data = fm.contents(atPath: blobURL(id).path) else {
            throw BlobError.notFound
        }
        return data
    }

    /// Delete every blob uploaded before `cutoff` (PLAN §7 TTL cleanup).
    /// Returns the number removed.
    func purge(before cutoff: Date) -> Int {
        var removed = 0
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasSuffix(".meta.json") {
            let id = String(name.dropLast(".meta.json".count))
            guard let metaData = fm.contents(atPath: root.appendingPathComponent(name).path),
                  let meta = try? JSONDecoder().decode(BlobMeta.self, from: metaData) else {
                continue // leave unreadable sidecars for a later sweep
            }
            if meta.ts < cutoff {
                try? fm.removeItem(at: root.appendingPathComponent("\(id).blob"))
                try? fm.removeItem(at: root.appendingPathComponent(name))
                removed += 1
            }
        }
        return removed
    }

    // MARK: Internals

    private func blobURL(_ id: String) -> URL {
        root.appendingPathComponent("\(id).blob")
    }

    private func metaURL(_ id: String) -> URL {
        root.appendingPathComponent("\(id).meta.json")
    }
}
