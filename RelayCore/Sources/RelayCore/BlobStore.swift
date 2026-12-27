import Foundation
import MeshCore

/// Blob metadata sidecar (`<uuid>.meta.json`) — the pre-SQLite on-disk shape,
/// still read when a relay is upgraded in place.
public struct BlobMeta: Codable, Sendable, Equatable {
    /// Byte size of the blob.
    public var size: Int
    /// Upload timestamp — drives TTL cleanup.
    public var ts: Date

    public init(size: Int, ts: Date) {
        self.size = size
        self.ts = ts
    }
}

/// Attachment blob store (PLAN §5/§7): bytes in `<dataDir>/blobs/<uuid>.blob`,
/// bookkeeping (owner, size, upload time, first download) in the relay's
/// SQLite database. Content is opaque client-encrypted bytes; the relay never
/// sees plaintext.
///
/// Abuse controls that the file-only store lacked:
/// - every blob records its **uploader**, so one identity's stored bytes are
///   capped (`maxBlobBytesPerIdentity`);
/// - uploads and reads refuse once the volume has less free space than
///   `minFreeBytes` (the disk-watermark, PLAN-v5 §5.4);
/// - a blob can be deleted a grace period after its first download
///   (`deleteAfterFetchSeconds`), since the recipient has persisted it.
public struct BlobStore: Sendable {
    private let db: RelayDatabase
    private let directory: URL
    private let maxBlobBytesPerIdentity: Int64
    private let minFreeBytes: Int64
    private let deleteAfterFetchSeconds: Int
    private let oneShotGraceSeconds: Int

    public init(dataDir: URL) throws {
        self.init(
            database: try RelayDatabase(path: dataDir.appendingPathComponent(RelayDatabase.fileName).path, legacyDataDir: dataDir),
            dataDir: dataDir
        )
    }

    public init(
        database: RelayDatabase,
        dataDir: URL,
        maxBlobBytesPerIdentity: Int = 268_435_456,
        minFreeBytes: Int64 = 0,
        deleteAfterFetchSeconds: Int = 0,
        oneShotGraceSeconds: Int = 0
    ) {
        self.db = database
        self.directory = dataDir.appendingPathComponent("blobs", isDirectory: true)
        self.maxBlobBytesPerIdentity = Int64(maxBlobBytesPerIdentity)
        self.minFreeBytes = minFreeBytes
        self.deleteAfterFetchSeconds = deleteAfterFetchSeconds
        self.oneShotGraceSeconds = oneShotGraceSeconds
    }

    /// Strict blob-ID check: canonical lowercase UUID only. This rejects path
    /// traversal outright — ids containing `/`, `..`, braces or uppercase are
    /// refused before any filesystem access.
    public static func isValidID(_ id: String) -> Bool {
        guard id.count == 36, id == id.lowercased() else { return false }
        return UUID(uuidString: id) != nil
    }

    /// Where the bytes for `id` live.
    public func fileURL(for id: String) -> URL {
        directory.appendingPathComponent("\(id).blob")
    }

    // MARK: Operations

    /// Store (or overwrite) a blob uploaded by `owner` (a routing ID, or nil
    /// for legacy callers). Throws on invalid ids, oversized bodies, an
    /// exhausted per-identity quota, or a nearly-full volume.
    public func put(
        id: String,
        data: Data,
        maxBytes: Int,
        owner: String? = nil,
        at now: Date = Date(),
        recipient: String? = nil,
        sha256: String? = nil,
        expiresAt: Date? = nil,
        oneShot: Bool = false
    ) async throws {
        guard Self.isValidID(id) else { throw BlobError.invalidID(id) }
        guard data.count <= maxBytes else {
            throw BlobError.tooLarge(size: data.count, limit: maxBytes)
        }
        try await checkStorage(forAdding: Int64(data.count), owner: owner, replacing: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(for: id), options: .atomic)
        try await db.upsertBlob(
            id: id, owner: owner, size: data.count, now: now,
            recipient: recipient, sha256: sha256, expiresAt: expiresAt, oneShot: oneShot
        )
    }

    /// Adopt a file already written to `staged` (streamed uploads) as blob `id`.
    public func adopt(
        id: String,
        staged: URL,
        size: Int,
        maxBytes: Int,
        owner: String?,
        at now: Date = Date(),
        recipient: String? = nil,
        sha256: String? = nil,
        expiresAt: Date? = nil,
        oneShot: Bool = false
    ) async throws {
        guard Self.isValidID(id) else { throw BlobError.invalidID(id) }
        guard size <= maxBytes else {
            throw BlobError.tooLarge(size: size, limit: maxBytes)
        }
        try await checkStorage(forAdding: Int64(size), owner: owner, replacing: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // replaceItem moves atomically within one volume.
        let destination = fileURL(for: id)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: destination)
        }
        try await db.upsertBlob(
            id: id, owner: owner, size: size, now: now,
            recipient: recipient, sha256: sha256, expiresAt: expiresAt, oneShot: oneShot
        )
    }

    /// Read a blob. Expired blobs (older than `ttlDays`, or past the
    /// delete-after-fetch window) read as not-found and are removed.
    public func get(id: String, ttlDays: Int, at now: Date = Date()) async throws -> Data {
        let url = try await locate(id: id, ttlDays: ttlDays, at: now)
        return try Data(contentsOf: url)
    }

    /// Resolve a live blob to its file and record the download, without
    /// reading it — the HTTP layer streams the file from here.
    public func locate(id: String, ttlDays: Int, at now: Date = Date()) async throws -> URL {
        guard Self.isValidID(id) else { throw BlobError.invalidID(id) }
        guard let record = try await db.blobRecord(id: id) else { throw BlobError.notFound }
        if try await isExpired(record, ttlDays: ttlDays, now: now) {
            try? await remove(id: id)
            throw BlobError.notFound
        }
        _ = try? await db.blobMarkFetched(id: id, now: now)
        return fileURL(for: id)
    }

    @discardableResult
    public func delete(id: String) async -> Bool {
        await remove(id: id)
    }

    /// Sweep expired blobs: past the TTL, or past the delete-after-fetch
    /// window. Returns the number removed.
    @discardableResult
    public func purge(before cutoff: Date, at now: Date = Date()) async -> Int {
        let expired = (try? await db.expiredBlobs(
            cutoffSeconds: cutoff.timeIntervalSince1970,
            deleteAfterFetchSeconds: deleteAfterFetchSeconds,
            now: now,
            oneShotGraceSeconds: oneShotGraceSeconds
        )) ?? []
        var removed = 0
        for id in expired where await remove(id: id) {
            removed += 1
        }
        // Abandoned resumable-upload staging files share the same TTL sweep.
        if let staged = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) {
            for url in staged where url.pathExtension == "upload" {
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modified < cutoff {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        return removed
    }

    /// Bytes one identity currently occupies.
    public func bytesUsed(owner: String) async -> Int64 {
        (try? await db.blobBytesUsed(owner: owner)) ?? 0
    }

    public func totalBytes() async -> Int64 {
        (try? await db.blobTotalBytes()) ?? 0
    }

    public func record(id: String) async -> BlobRecord? {
        try? await db.blobRecord(id: id)
    }

    // MARK: Resumable uploads

    /// Where an in-progress resumable upload is staged (`<id>.upload`).
    public func uploadURL(for id: String) -> URL {
        directory.appendingPathComponent("\(id).upload")
    }

    /// Bytes already received for an in-progress upload (0 when none).
    public func uploadOffset(id: String) -> Int {
        guard Self.isValidID(id) else { return 0 }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: uploadURL(for: id).path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return 0 }
        return size
    }

    /// Append one received chunk file at `offset`, returning the new offset.
    /// The offset must equal the staged file's current length (no overlaps,
    /// no gaps). `maxBytes` is checked before writing anything.
    @discardableResult
    public func appendUpload(id: String, from chunk: URL, at offset: Int, maxBytes: Int) throws -> Int {
        guard Self.isValidID(id) else { throw BlobError.invalidID(id) }
        let current = uploadOffset(id: id)
        guard current == offset else { throw BlobError.offsetMismatch(expected: current) }
        let chunkSize = (try? FileManager.default.attributesOfItem(atPath: chunk.path)[.size] as? NSNumber)?.intValue ?? 0
        guard current + chunkSize <= maxBytes else {
            throw BlobError.tooLarge(size: current + chunkSize, limit: maxBytes)
        }
        guard let source = try? FileHandle(forReadingFrom: chunk) else {
            throw BlobError.ioFailure("could not open chunk file")
        }
        defer { try? source.close() }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destinationURL = uploadURL(for: id)
            if !FileManager.default.fileExists(atPath: destinationURL.path) {
                guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
                    throw BlobError.ioFailure("could not create staged upload")
                }
            }
            let destination = try FileHandle(forWritingTo: destinationURL)
            defer { try? destination.close() }
            try destination.seekToEnd()
            var written = current
            while true {
                let part = try source.read(upToCount: 1 << 20) ?? Data()
                if part.isEmpty { break }
                try destination.write(contentsOf: part)
                written += part.count
            }
            return written
        } catch let error as BlobError {
            throw error
        } catch {
            throw BlobError.ioFailure(error.localizedDescription)
        }
    }

    /// Throw away a partial upload.
    public func discardUpload(id: String) {
        try? FileManager.default.removeItem(at: uploadURL(for: id))
    }

    /// SHA-256 of a staged upload file (lowercase hex).
    public func uploadSHA256(id: String) throws -> String {
        let url = uploadURL(for: id)
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw BlobError.notFound
        }
        defer { try? handle.close() }
        var stream = SHA256Stream()
        while true {
            let part = try handle.read(upToCount: 1 << 20) ?? Data()
            if part.isEmpty { break }
            stream.update(part)
        }
        return stream.finalizeHex()
    }

    // MARK: Internals

    private func isExpired(_ record: BlobRecord, ttlDays: Int, now: Date) async throws -> Bool {
        if record.createdAt.addingTimeInterval(Double(ttlDays) * 86_400) <= now {
            return true
        }
        if let perBlobExpiry = record.expiresAt, perBlobExpiry <= now {
            return true
        }
        let grace = record.oneShot
            ? (oneShotGraceSeconds > 0 ? oneShotGraceSeconds : deleteAfterFetchSeconds)
            : deleteAfterFetchSeconds
        if grace > 0, let firstFetched = record.firstFetchedAt,
           now.timeIntervalSince(firstFetched) >= Double(grace) {
            return true
        }
        return !FileManager.default.fileExists(atPath: fileURL(for: record.id).path)
    }

    private func checkStorage(forAdding bytes: Int64, owner: String?, replacing id: String) async throws {
        if minFreeBytes > 0, let available = DiskSpace.available(at: directory.path), available < minFreeBytes {
            throw BlobError.storageFull
        }
        guard let owner else { return }
        var used = try await db.blobBytesUsed(owner: owner)
        // An overwrite by the same owner frees its previous bytes first.
        if let existing = try await db.blobRecord(id: id), existing.owner == owner {
            used -= Int64(existing.size)
        }
        guard used + bytes <= maxBlobBytesPerIdentity else {
            throw BlobError.quotaExceeded(limit: maxBlobBytesPerIdentity)
        }
    }

    private func remove(id: String) async -> Bool {
        let existed = (try? await db.deleteBlob(id: id)) ?? false
        try? FileManager.default.removeItem(at: fileURL(for: id))
        // Pre-SQLite sidecar, if still around.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).meta.json"))
        return existed
    }
}
