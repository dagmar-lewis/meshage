import Foundation
import MeshCore
import SQLite3

/// A value bound to (or read from) a SQLite column.
public enum SQLValue: Sendable, Equatable {
    case null
    case int(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    init(_ value: Int) { self = .int(Int64(value)) }
    init(_ value: Bool) { self = .int(value ? 1 : 0) }
}

public enum RelayDatabaseError: Error, Equatable {
    case open(String)
    case prepare(String)
    case step(String)
}

extension RelayDatabaseError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .open(message): return "Could not open the relay database: \(message)"
        case let .prepare(message): return "Could not prepare a database statement: \(message)"
        case let .step(message): return "A database statement failed: \(message)"
        }
    }
}

/// One result row. Only valid inside the `query` mapping closure.
public struct SQLRow {
    private let statement: OpaquePointer

    init(statement: OpaquePointer) {
        self.statement = statement
    }

    public func int(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
    public func double(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
    public func bool(_ index: Int32) -> Bool { sqlite3_column_int64(statement, index) != 0 }

    public func text(_ index: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: bytes)
    }

    public func optionalText(_ index: Int32) -> String? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : text(index)
    }

    public func optionalDouble(_ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : double(index)
    }

    public func optionalInt(_ index: Int32) -> Int64? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : int(index)
    }

    public func blob(_ index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    public func value(_ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .int(int(index))
        case SQLITE_FLOAT: return .real(double(index))
        case SQLITE_TEXT: return .text(text(index))
        case SQLITE_BLOB: return .blob(blob(index))
        default: return .null
        }
    }
}

/// sqlite3's SQLITE_TRANSIENT destructor (tell SQLite to copy the bound text).
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The relay's single SQLite database (PLAN-v5 §5.4), in WAL mode behind one
/// actor so the connection is never touched from two places at once. WAL lets
/// readers proceed while a writer commits, and `synchronous=NORMAL` keeps the
/// per-message cost at a write to the log rather than an fsync per envelope —
/// the durability unit is the process, not the power cable.
///
/// GRDB is deliberately not used: its Linux support "is not automatically
/// tested, and not officially maintained", and the relay runs on Linux.
public actor RelayDatabase {
    /// Bumped whenever `migrate` gains a step.
    public static let schemaVersion: Int = 2

    /// Default file name inside the data directory.
    public static let fileName = "relay.db"

    nonisolated private let handle: OpaquePointer
    public let path: String

    /// Open (or create) the database at `path` and bring its schema up to
    /// date. When `legacyDataDir` is given, the pre-SQLite file stores there
    /// are imported once (before anything else can touch the database).
    public init(path: String, legacyDataDir: URL? = nil) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let opened = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            throw RelayDatabaseError.open(message)
        }
        handle = opened
        self.path = path

        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
        try execute("PRAGMA busy_timeout=5000")
        try execute("PRAGMA wal_autocheckpoint=1000")
        try migrate()
        if let legacyDataDir {
            try importLegacyFileStores(dataDir: legacyDataDir)
        }
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    // MARK: Statements

    /// Run one or more statements that return no rows.
    public func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errorPointer)
            throw RelayDatabaseError.step(message)
        }
    }

    /// Run one bound statement to completion.
    public func run(_ sql: String, _ params: [SQLValue] = []) throws {
        let statement = try prepare(sql, params)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw RelayDatabaseError.step(lastError)
        }
    }

    /// Run a query and map every row.
    public func query<T>(_ sql: String, _ params: [SQLValue] = [], _ map: (SQLRow) throws -> T) throws -> [T] {
        let statement = try prepare(sql, params)
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                rows.append(try map(SQLRow(statement: statement)))
            } else if result == SQLITE_DONE {
                break
            } else {
                throw RelayDatabaseError.step(lastError)
            }
        }
        return rows
    }

    /// First column of the first row, or nil.
    public func scalar(_ sql: String, _ params: [SQLValue] = []) throws -> SQLValue? {
        try query(sql, params) { $0.value(0) }.first
    }

    public func scalarInt(_ sql: String, _ params: [SQLValue] = []) throws -> Int64 {
        switch try scalar(sql, params) {
        case let .int(value)?: return value
        case let .real(value)?: return Int64(value)
        default: return 0
        }
    }

    /// Rows changed by the most recent statement.
    public var changes: Int {
        Int(sqlite3_changes(handle))
    }

    /// Run `body` inside one immediate transaction; rolls back on throw.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// True when the database accepts a write (used by `/ready`).
    public func isWritable() -> Bool {
        (try? run("INSERT OR REPLACE INTO meta(key, value) VALUES('health_check', strftime('%s','now'))")) != nil
    }

    // MARK: Schema

    private func migrate() throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS meta(
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        -- Queued envelopes. `seq` is the global arrival order and doubles as
        -- the opaque fetch cursor; (recipient, envelope_id) uniqueness makes
        -- sender retries idempotent.
        CREATE TABLE IF NOT EXISTS inbox(
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            recipient TEXT NOT NULL,
            envelope_id TEXT NOT NULL,
            sender TEXT NOT NULL,
            type TEXT NOT NULL,
            sender_ts INTEGER NOT NULL DEFAULT 0,
            enqueued_at INTEGER NOT NULL,
            expires_at INTEGER NOT NULL,
            payload BLOB NOT NULL,
            UNIQUE(recipient, envelope_id)
        );
        CREATE INDEX IF NOT EXISTS inbox_recipient_seq ON inbox(recipient, seq);
        CREATE INDEX IF NOT EXISTS inbox_expires ON inbox(expires_at);
        CREATE INDEX IF NOT EXISTS inbox_sender ON inbox(sender);

        CREATE TABLE IF NOT EXISTS registrations(
            routing_id TEXT PRIMARY KEY,
            pub TEXT NOT NULL,
            first_seen REAL NOT NULL,
            last_seen REAL NOT NULL,
            daily_count INTEGER NOT NULL DEFAULT 0,
            daily_day TEXT NOT NULL DEFAULT ''
        );

        -- Recipient-controlled: mail from `sender` is accepted-and-dropped
        -- for `recipient` (the sender still gets relayReceived).
        CREATE TABLE IF NOT EXISTS blocks(
            recipient TEXT NOT NULL,
            sender TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY(recipient, sender)
        );

        -- Operator-controlled: the identity may not connect or send at all.
        CREATE TABLE IF NOT EXISTS bans(
            routing_id TEXT PRIMARY KEY,
            created_at REAL NOT NULL,
            reason TEXT NOT NULL DEFAULT ''
        );

        -- Blob metadata; the bytes themselves stay in files under blobs/.
        CREATE TABLE IF NOT EXISTS blobs(
            id TEXT PRIMARY KEY,
            owner TEXT,
            size INTEGER NOT NULL,
            created_at REAL NOT NULL,
            first_fetched_at REAL,
            fetched_count INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS blobs_owner ON blobs(owner);

        -- Tombstones for envelopes removed from an inbox: lets a sender query
        -- relayStatus after ack/expiry/eviction without keeping payloads.
        CREATE TABLE IF NOT EXISTS inbox_status(
            recipient TEXT NOT NULL,
            envelope_id TEXT NOT NULL,
            sender TEXT NOT NULL,
            state TEXT NOT NULL,
            removed_at INTEGER NOT NULL,
            expires_at INTEGER,
            PRIMARY KEY(recipient, envelope_id)
        );
        CREATE INDEX IF NOT EXISTS inbox_status_envelope ON inbox_status(envelope_id, sender);
        CREATE INDEX IF NOT EXISTS inbox_status_removed ON inbox_status(removed_at);

        -- Recipient-synced allowlist for the unknown-sender quarantine gate.
        CREATE TABLE IF NOT EXISTS allows(
            recipient TEXT NOT NULL,
            sender TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY(recipient, sender)
        );
        CREATE TABLE IF NOT EXISTS allow_sync(
            recipient TEXT PRIMARY KEY,
            synced_at REAL NOT NULL
        );

        -- Operator shadow bans: accept-and-drop like a block, without telling
        -- the sender (and without closing their socket).
        CREATE TABLE IF NOT EXISTS shadow_bans(
            routing_id TEXT PRIMARY KEY,
            reason TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL
        );

        -- Push preferences: alert pushes can be muted per conversation or all.
        CREATE TABLE IF NOT EXISTS push_prefs(
            recipient TEXT PRIMARY KEY,
            alert_push INTEGER NOT NULL DEFAULT 1,
            muted_conversations TEXT NOT NULL DEFAULT '[]',
            updated_at REAL NOT NULL
        );

        -- Signed abuse reports from authenticated identities.
        CREATE TABLE IF NOT EXISTS reports(
            id TEXT PRIMARY KEY,
            reporter TEXT NOT NULL,
            accused TEXT NOT NULL,
            message_ids TEXT NOT NULL,
            reason TEXT,
            created_at REAL NOT NULL,
            status TEXT NOT NULL DEFAULT 'open',
            resolved_at REAL
        );
        CREATE INDEX IF NOT EXISTS reports_status ON reports(status, created_at);

        -- Hosted signed contact cards (short-link sharing).
        CREATE TABLE IF NOT EXISTS cards(
            routing_id TEXT PRIMARY KEY,
            body BLOB NOT NULL,
            updated_at REAL NOT NULL
        );

        -- Operator audit trail (bans, rotations, pruning, settings, reports).
        CREATE TABLE IF NOT EXISTS audit_log(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            action TEXT NOT NULL,
            target TEXT NOT NULL DEFAULT '',
            detail TEXT NOT NULL DEFAULT '',
            actor TEXT NOT NULL DEFAULT 'admin',
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS audit_created ON audit_log(created_at);
        CREATE TABLE IF NOT EXISTS quota_overrides(
            routing_id TEXT PRIMARY KEY,
            max_inbox INTEGER,
            max_inbox_bytes INTEGER,
            max_per_sender INTEGER,
            daily_message_limit INTEGER,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS inbox_recipient_sender ON inbox(recipient, sender);
        CREATE INDEX IF NOT EXISTS inbox_envelope ON inbox(envelope_id);
        """)
        // Columns added after v1 (ALTER keeps pre-existing relay.db usable).
        try ensureColumn("inbox", "quarantined", "INTEGER NOT NULL DEFAULT 0")
        try ensureColumn("blobs", "recipient", "TEXT")
        try ensureColumn("blobs", "sha256", "TEXT")
        try ensureColumn("blobs", "expires_at", "REAL")
        try ensureColumn("blobs", "one_shot", "INTEGER NOT NULL DEFAULT 0")
        try ensureColumn("bans", "expires_at", "REAL")
        try execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '\(Self.schemaVersion)')")
    }

    /// Add a column only when `PRAGMA table_info` lacks it (SQLite has no
    /// `ADD COLUMN IF NOT EXISTS`). Table/column/definition are static SQL.
    private func ensureColumn(_ table: String, _ column: String, _ definition: String) throws {
        let existing = try query("PRAGMA table_info(\(table))") { $0.text(1) }
        guard !existing.contains(column) else { return }
        try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
    }

    /// Import the pre-SQLite file stores (`inboxes/*.envelope`,
    /// `registered/*.json`, `blobs/*.meta.json`) into the database once, so a
    /// relay upgraded in place keeps its queued mail. Idempotent: the flag in
    /// `meta` makes a second call a no-op, and inbox files are removed only
    /// after their rows committed.
    public func importLegacyFileStores(dataDir: URL) throws {
        if let done = try scalar("SELECT value FROM meta WHERE key = 'legacy_imported'"), done != .null { return }
        let fm = FileManager.default

        // Inboxes.
        let inboxesRoot = dataDir.appendingPathComponent("inboxes", isDirectory: true)
        let iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var importedEnvelopes = 0
        if let recipients = try? fm.contentsOfDirectory(atPath: inboxesRoot.path) {
            for recipient in recipients where RoutingID.isValid(recipient) {
                let dir = inboxesRoot.appendingPathComponent(recipient, isDirectory: true)
                for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".envelope") {
                    let file = dir.appendingPathComponent(name)
                    guard let data = fm.contents(atPath: file.path), let envelope = try? Envelope.decode(data) else {
                        try? fm.removeItem(at: file) // corrupt: never let one bad file wedge an inbox
                        continue
                    }
                    let base = String(name.dropLast(".envelope".count))
                    let enqueued = base.count > 37 ? (iso8601.date(from: String(base.dropLast(37))) ?? Date()) : Date()
                    let senderID = envelope.senderBundle.map { Fingerprint.routingID(for: $0) } ?? ""
                    try run("""
                        INSERT OR IGNORE INTO inbox(recipient, envelope_id, sender, type, sender_ts, enqueued_at, expires_at, payload)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                        """, [
                            .text(recipient), .text(envelope.id), .text(senderID),
                            .text(envelope.type.rawValue), .int(Int64(envelope.ts ?? 0)),
                            .int(Int64(enqueued.timeIntervalSince1970 * 1000)),
                            .int(Int64(enqueued.addingTimeInterval(7 * 86_400).timeIntervalSince1970 * 1000)),
                            .blob(data),
                        ])
                    importedEnvelopes += 1
                    try? fm.removeItem(at: file)
                }
            }
        }

        // Registrations.
        let registeredRoot = dataDir.appendingPathComponent("registered", isDirectory: true)
        var importedRegistrations = 0
        for name in (try? fm.contentsOfDirectory(atPath: registeredRoot.path)) ?? [] where name.hasSuffix(".json") {
            guard let data = fm.contents(atPath: registeredRoot.appendingPathComponent(name).path),
                  let record = try? JSONDecoder().decode(RegistrationRecord.self, from: data) else { continue }
            try run("""
                INSERT OR REPLACE INTO registrations(routing_id, pub, first_seen, last_seen, daily_count, daily_day)
                VALUES(?, ?, ?, ?, ?, ?)
                """, [
                    .text(record.routingID), .text(record.pub),
                    .real(record.firstSeen.timeIntervalSince1970), .real(record.lastSeen.timeIntervalSince1970),
                    .int(Int64(record.dailyMessageCount)), .text(record.dailyMessageDay),
                ])
            importedRegistrations += 1
        }

        // Blob sidecars.
        let blobsRoot = dataDir.appendingPathComponent("blobs", isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: blobsRoot.path)) ?? [] where name.hasSuffix(".meta.json") {
            guard let data = fm.contents(atPath: blobsRoot.appendingPathComponent(name).path),
                  let meta = try? JSONDecoder().decode(BlobMeta.self, from: data) else { continue }
            let id = String(name.dropLast(".meta.json".count))
            guard BlobStore.isValidID(id) else { continue }
            try run("""
                INSERT OR REPLACE INTO blobs(id, owner, size, created_at, first_fetched_at, fetched_count)
                VALUES(?, NULL, ?, ?, NULL, 0)
                """, [.text(id), .int(Int64(meta.size)), .real(meta.ts.timeIntervalSince1970)])
        }

        try run("INSERT OR REPLACE INTO meta(key, value) VALUES('legacy_imported', ?)", [.text("\(importedEnvelopes)/\(importedRegistrations)")])
    }

    // MARK: Internals

    private var lastError: String {
        String(cString: sqlite3_errmsg(handle))
    }

    private func prepare(_ sql: String, _ params: [SQLValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let prepared = statement else {
            let message = lastError
            sqlite3_finalize(statement)
            throw RelayDatabaseError.prepare(message)
        }
        for (offset, value) in params.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null:
                result = sqlite3_bind_null(prepared, index)
            case let .int(number):
                result = sqlite3_bind_int64(prepared, index, number)
            case let .real(number):
                result = sqlite3_bind_double(prepared, index, number)
            case let .text(string):
                result = sqlite3_bind_text(prepared, index, string, -1, sqliteTransient)
            case let .blob(data):
                result = data.withUnsafeBytes { buffer -> Int32 in
                    guard let base = buffer.baseAddress else {
                        return sqlite3_bind_zeroblob(prepared, index, 0)
                    }
                    return sqlite3_bind_blob(prepared, index, base, Int32(data.count), sqliteTransient)
                }
            }
            guard result == SQLITE_OK else {
                sqlite3_finalize(prepared)
                throw RelayDatabaseError.prepare(lastError)
            }
        }
        return prepared
    }
}
