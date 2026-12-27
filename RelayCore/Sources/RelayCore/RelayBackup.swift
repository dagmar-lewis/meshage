import Foundation
import MeshCore
import SQLite3

public enum RelayBackupError: Error, Equatable, LocalizedError {
    case sourceMissing(String)
    case destinationNotEmpty(String)
    case verificationFailed(String)
    case restoreRefused(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case let .sourceMissing(path): return "relay data directory has no relay.db at \(path)"
        case let .destinationNotEmpty(path): return "destination is not empty: \(path) (pass --force to overwrite)"
        case let .verificationFailed(why): return "backup verification failed: \(why)"
        case let .restoreRefused(why): return "restore refused: \(why)"
        case let .io(why): return "backup I/O failed: \(why)"
        }
    }
}

/// Consistent online backup / verified restore of the relay's data directory
/// (SQLite database via the online backup API, blobs, relay identity) plus a
/// checksum manifest. Safe to run while the relay is serving: SQLite's backup
/// API takes a transactionally consistent snapshot including WAL contents.
///
/// Layout mirrors `<dataDir>`:
///   relay.db, blobs/<uuid>.blob, relay-identity.json, backup-manifest.json
public enum RelayBackup {
    public static let manifestName = "backup-manifest.json"

    public struct FileEntry: Codable, Equatable, Sendable {
        public var path: String
        public var size: Int64
        public var sha256: String

        public init(path: String, size: Int64, sha256: String) {
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    public struct Manifest: Codable, Equatable, Sendable {
        public var version: Int
        public var createdAt: Date
        public var schemaVersion: Int
        public var files: [FileEntry]

        public init(version: Int = 1, createdAt: Date, schemaVersion: Int, files: [FileEntry]) {
            self.version = version
            self.createdAt = createdAt
            self.schemaVersion = schemaVersion
            self.files = files
        }
    }

    /// Snapshot `<dataDir>` into a fresh/empty `<backupDir>`.
    public static func backup(dataDir: URL, to backupDir: URL, now: Date = Date()) throws {
        let fm = FileManager.default
        let sourceDB = dataDir.appendingPathComponent(RelayDatabase.fileName)
        guard fm.fileExists(atPath: sourceDB.path) else {
            throw RelayBackupError.sourceMissing(dataDir.path)
        }
        if fm.fileExists(atPath: backupDir.path) {
            let contents = (try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? []
            guard contents.isEmpty else {
                throw RelayBackupError.destinationNotEmpty(backupDir.path)
            }
        }
        do {
            try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        } catch {
            throw RelayBackupError.io(error.localizedDescription)
        }

        let destDB = backupDir.appendingPathComponent(RelayDatabase.fileName)
        try copyDatabaseOnline(from: sourceDB, to: destDB)

        var entries: [FileEntry] = []
        entries.append(try entry(for: destDB, relativeTo: backupDir, name: RelayDatabase.fileName))

        // Blobs: copy every regular file under blobs/.
        let sourceBlobs = dataDir.appendingPathComponent("blobs", isDirectory: true)
        let destBlobs = backupDir.appendingPathComponent("blobs", isDirectory: true)
        if fm.fileExists(atPath: sourceBlobs.path) {
            try fm.createDirectory(at: destBlobs, withIntermediateDirectories: true)
            let names = (try? fm.contentsOfDirectory(atPath: sourceBlobs.path)) ?? []
            for name in names.sorted() where !name.hasPrefix(".") {
                let from = sourceBlobs.appendingPathComponent(name)
                let to = destBlobs.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: from.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                try fm.copyItem(at: from, to: to)
                entries.append(try entry(for: to, relativeTo: backupDir, name: "blobs/\(name)"))
            }
        }

        // Relay identity (keep the pinned key alive across restore).
        let identityName = RelayIdentity.fileName
        let identityURL = dataDir.appendingPathComponent(identityName)
        if fm.fileExists(atPath: identityURL.path) {
            let to = backupDir.appendingPathComponent(identityName)
            try fm.copyItem(at: identityURL, to: to)
            entries.append(try entry(for: to, relativeTo: backupDir, name: identityName))
        }

        let manifest = Manifest(
            createdAt: now,
            schemaVersion: RelayDatabase.schemaVersion,
            files: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: backupDir.appendingPathComponent(manifestName), options: .atomic)
    }

    /// Check the manifest and every file's size + SHA-256.
    @discardableResult
    public static func verify(backupDir: URL) throws -> Manifest {
        let fm = FileManager.default
        let manifestURL = backupDir.appendingPathComponent(manifestName)
        guard let data = try? Data(contentsOf: manifestURL) else {
            throw RelayBackupError.verificationFailed("missing \(manifestName)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: Manifest
        do {
            manifest = try decoder.decode(Manifest.self, from: data)
        } catch {
            throw RelayBackupError.verificationFailed("manifest unreadable: \(error)")
        }
        guard manifest.version == 1 else {
            throw RelayBackupError.verificationFailed("unsupported manifest version \(manifest.version)")
        }
        for entry in manifest.files {
            let file = backupDir.appendingPathComponent(entry.path)
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                throw RelayBackupError.verificationFailed("missing file \(entry.path)")
            }
            guard size == entry.size else {
                throw RelayBackupError.verificationFailed("\(entry.path) size \(size) != manifest \(entry.size)")
            }
            guard let sha = try? sha256Hex(ofFile: file), sha == entry.sha256 else {
                throw RelayBackupError.verificationFailed("\(entry.path) checksum mismatch")
            }
        }
        return manifest
    }

    /// Restore a verified backup into `dataDir`. Refuses to overwrite an
    /// existing relay.db unless `force` is true.
    @discardableResult
    public static func restore(from backupDir: URL, to dataDir: URL, force: Bool = false) throws -> Manifest {
        let manifest = try verify(backupDir: backupDir)
        let fm = FileManager.default
        let targetDB = dataDir.appendingPathComponent(RelayDatabase.fileName)
        if fm.fileExists(atPath: targetDB.path), !force {
            throw RelayBackupError.restoreRefused("\(targetDB.path) already exists (pass --force to overwrite)")
        }
        do {
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
            if force {
                // Stale WAL/SHM beside a replaced database would corrupt it.
                for suffix in ["-wal", "-shm"] {
                    try? fm.removeItem(at: dataDir.appendingPathComponent(RelayDatabase.fileName + suffix))
                }
            }
            for entry in manifest.files {
                let src = backupDir.appendingPathComponent(entry.path)
                let dst = dataDir.appendingPathComponent(entry.path)
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dst.path) {
                    _ = try fm.replaceItemAt(dst, withItemAt: src)
                } else {
                    try fm.copyItem(at: src, to: dst)
                }
            }
        } catch {
            throw RelayBackupError.io(error.localizedDescription)
        }
        // Verify the restored database and every file landed intact.
        for entry in manifest.files {
            let file = dataDir.appendingPathComponent(entry.path)
            guard let sha = try? sha256Hex(ofFile: file), sha == entry.sha256 else {
                throw RelayBackupError.verificationFailed("restored \(entry.path) checksum mismatch")
            }
        }
        return manifest
    }

    // MARK: Internals

    private static func copyDatabaseOnline(from source: URL, to destination: URL) throws {
        var src: OpaquePointer?
        var dst: OpaquePointer?
        let srcFlags = SQLITE_OPEN_READWRITE
        let dstFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(source.path, &src, srcFlags, nil) == SQLITE_OK, let sourceHandle = src else {
            let message = src.map { String(cString: sqlite3_errmsg($0)) } ?? "could not open source database"
            if let src { sqlite3_close(src) }
            throw RelayBackupError.io(message)
        }
        defer { sqlite3_close(sourceHandle) }
        // A destination left from an aborted run must not keep stale pages.
        try? FileManager.default.removeItem(at: destination)
        guard sqlite3_open_v2(destination.path, &dst, dstFlags, nil) == SQLITE_OK, let destHandle = dst else {
            let message = dst.map { String(cString: sqlite3_errmsg($0)) } ?? "could not open destination database"
            if let dst { sqlite3_close(dst) }
            throw RelayBackupError.io(message)
        }
        defer { sqlite3_close(destHandle) }

        guard let backup = sqlite3_backup_init(destHandle, "main", sourceHandle, "main") else {
            throw RelayBackupError.io(String(cString: sqlite3_errmsg(destHandle)))
        }
        var stepResult: Int32
        repeat {
            stepResult = sqlite3_backup_step(backup, 256)
            if stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED {
                usleep(10_000)
            }
        } while stepResult == SQLITE_OK || stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED
        let finish = sqlite3_backup_finish(backup)
        if stepResult != SQLITE_DONE || finish != SQLITE_OK {
            throw RelayBackupError.io("sqlite online backup failed (step=\(stepResult), finish=\(finish))")
        }
    }

    private static func entry(for url: URL, relativeTo root: URL, name: String) throws -> FileEntry {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            throw RelayBackupError.io("could not stat \(name)")
        }
        return FileEntry(path: name, size: size, sha256: try sha256Hex(ofFile: url))
    }

    private static func sha256Hex(ofFile url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw RelayBackupError.io("could not open \(url.path)")
        }
        defer { try? handle.close() }
        var stream = SHA256Stream()
        while true {
            let chunk = try? handle.read(upToCount: 1 << 20) ?? Data()
            guard let chunk, !chunk.isEmpty else { break }
            stream.update(chunk)
        }
        return stream.finalizeHex()
    }
}
