import Foundation
import MeshCore

// All store SQL lives on the database actor so a transaction body can call
// straight into the connection. The public stores (`InboxStore`, …) are thin
// facades over these methods and keep the names the hub and tests use.

public enum InboxError: Error, Equatable {
    case quotaExceeded(limit: Int)
    /// The recipient's queued envelope bytes would exceed their byte cap.
    case byteQuotaExceeded(limit: Int64)
    /// One sender already holds the maximum unacked envelopes for this inbox.
    case perSenderQuotaExceeded(limit: Int)
    /// The data volume is below the free-space watermark (PLAN-v5 §5.4).
    case storageFull
}

/// What one enqueue did (for hub metrics): whether a row inserted, plus how
/// many rows were evicted to make room and whether any expired row was swept.
public struct InboxEnqueueOutcome: Sendable, Equatable {
    public var inserted: Bool
    public var evicted: Int
    public var expired: Int

    public init(inserted: Bool, evicted: Int = 0, expired: Int = 0) {
        self.inserted = inserted
        self.evicted = evicted
        self.expired = expired
    }
}

/// One page of a cursor-paginated fetch.
public struct InboxPage: Sendable, Equatable {
    public var envelopes: [Envelope]
    /// Opaque resume cursor for the next page (nil when nothing is left).
    public var nextCursor: String?
    /// Envelopes still queued after this page.
    public var remaining: Int
    /// Age of the oldest envelope in this page, ms (for queue-age metrics).
    public var oldestAgeMs: Int64?

    public init(envelopes: [Envelope], nextCursor: String?, remaining: Int, oldestAgeMs: Int64? = nil) {
        self.envelopes = envelopes
        self.nextCursor = nextCursor
        self.remaining = remaining
        self.oldestAgeMs = oldestAgeMs
    }
}

public enum BlobError: Error, Equatable {
    case invalidID(String)
    case tooLarge(size: Int, limit: Int)
    case notFound
    /// This identity's stored blob bytes would exceed its quota.
    case quotaExceeded(limit: Int64)
    /// The data volume is below the free-space watermark.
    case storageFull
    /// A resumable upload resumed at the wrong offset.
    case offsetMismatch(expected: Int)
    case ioFailure(String)
}

/// One stored blob's bookkeeping.
public struct BlobRecord: Sendable, Equatable {
    public var id: String
    public var owner: String?
    public var size: Int
    public var createdAt: Date
    public var firstFetchedAt: Date?
    public var fetchedCount: Int
    /// Recipient routing ID bound at upload; nil on pre-v2 blobs.
    public var recipient: String?
    /// Hex SHA-256 of the ciphertext declared at upload; nil on pre-v2 blobs.
    public var sha256: String?
    /// Per-blob expiry (sender-chosen TTL capped by relay TTL); nil = relay TTL.
    public var expiresAt: Date?
    /// Delete shortly after first download (single-use attachment).
    public var oneShot: Bool
}

/// An operator ban.
public struct BanRecord: Sendable, Equatable {
    public var routingID: String
    public var reason: String
    public var createdAt: Date
    /// Nil = permanent; otherwise the ban lapses automatically.
    public var expiresAt: Date?
}

/// One queued envelope row as read from the inbox.
public struct InboxRow: Sendable, Equatable {
    public var seq: Int64
    public var envelope: Envelope
    public var enqueuedAt: Int64
}

/// Tombstone state helpers for `inbox_status`.
enum InboxTombstoneState: String {
    case acked
    case expired
    case evicted
}

// MARK: - Inbox

extension RelayDatabase {
    /// Commit one envelope. Idempotent per (recipient, envelope id) while the
    /// row is still queued; a retry after the recipient acked it re-queues
    /// (clients dedupe by envelope id) and clears the old tombstone.
    ///
    /// Enforces count, byte, and per-sender quotas for the bucket
    /// (`quarantined` selects the request bucket). Under `.dropOldest` the
    /// oldest rows by expiry (call offers before text) are removed and
    /// recorded as evicted tombstones.
    func enqueueInbox(
        routingID: String,
        envelope: Envelope,
        maxInbox: Int,
        nowMs: Int64,
        ttlMs: Int64,
        eviction: InboxEvictionPolicy,
        maxInboxBytes: Int64 = .max,
        maxPerSender: Int = .max,
        quarantined: Bool = false
    ) throws -> InboxEnqueueOutcome {
        let senderID = envelope.senderBundle.map { Fingerprint.routingID(for: $0) } ?? ""
        let payload = try envelope.encoded()
        let payloadSize = Int64(payload.count)
        return try transaction {
            // A duplicate retry (row still queued) is a no-op confirmation.
            if try scalarInt(
                "SELECT COUNT(*) FROM inbox WHERE recipient = ? AND envelope_id = ?",
                [.text(routingID), .text(envelope.id)]
            ) > 0 {
                return InboxEnqueueOutcome(inserted: false)
            }
            func bucketCount() throws -> Int64 {
                try scalarInt(
                    "SELECT COUNT(*) FROM inbox WHERE recipient = ? AND quarantined = ? AND expires_at > ?",
                    [.text(routingID), .int(quarantined ? 1 : 0), .int(nowMs)]
                )
            }
            func bucketBytes() throws -> Int64 {
                try scalarInt(
                    "SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM inbox WHERE recipient = ? AND quarantined = ? AND expires_at > ?",
                    [.text(routingID), .int(quarantined ? 1 : 0), .int(nowMs)]
                )
            }
            func senderCount() throws -> Int64 {
                try scalarInt(
                    "SELECT COUNT(*) FROM inbox WHERE recipient = ? AND quarantined = ? AND sender = ? AND expires_at > ?",
                    [.text(routingID), .int(quarantined ? 1 : 0), .text(senderID), .int(nowMs)]
                )
            }

            var evicted = 0
            func evictOne(sender: String?) throws -> Bool {
                guard try evictOldestInboxRow(
                    routingID: routingID,
                    quarantined: quarantined,
                    sender: sender,
                    nowMs: nowMs
                ) else { return false }
                evicted += 1
                return true
            }

            if maxInbox > 0, try bucketCount() >= Int64(maxInbox) {
                switch eviction {
                case .rejectNew:
                    throw InboxError.quotaExceeded(limit: maxInbox)
                case .dropOldest:
                    var guardCount = 0
                    while try bucketCount() >= Int64(maxInbox), guardCount < 10_000 {
                        guard try evictOne(sender: nil) else { throw InboxError.quotaExceeded(limit: maxInbox) }
                        guardCount += 1
                    }
                }
            }
            if maxInboxBytes > 0, try bucketBytes() + payloadSize > maxInboxBytes {
                switch eviction {
                case .rejectNew:
                    throw InboxError.byteQuotaExceeded(limit: maxInboxBytes)
                case .dropOldest:
                    var guardCount = 0
                    while try bucketBytes() + payloadSize > maxInboxBytes, guardCount < 10_000 {
                        guard try evictOne(sender: nil) else { throw InboxError.byteQuotaExceeded(limit: maxInboxBytes) }
                        guardCount += 1
                    }
                }
            }
            if maxPerSender > 0, try senderCount() >= Int64(maxPerSender) {
                switch eviction {
                case .rejectNew:
                    throw InboxError.perSenderQuotaExceeded(limit: maxPerSender)
                case .dropOldest:
                    var guardCount = 0
                    while try senderCount() >= Int64(maxPerSender), guardCount < 10_000 {
                        guard try evictOne(sender: senderID) else {
                            throw InboxError.perSenderQuotaExceeded(limit: maxPerSender)
                        }
                        guardCount += 1
                    }
                }
            }

            // Re-enqueue after expiry/eviction clears the old tombstone.
            try run(
                "DELETE FROM inbox_status WHERE recipient = ? AND envelope_id = ?",
                [.text(routingID), .text(envelope.id)]
            )
            try run("""
                INSERT OR IGNORE INTO inbox(recipient, envelope_id, sender, type, sender_ts, enqueued_at, expires_at, payload, quarantined)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(routingID), .text(envelope.id), .text(senderID), .text(envelope.type.rawValue),
                    .int(Int64(envelope.ts ?? 0)), .int(nowMs), .int(nowMs + ttlMs), .blob(payload),
                    .int(quarantined ? 1 : 0),
                ])
            return InboxEnqueueOutcome(inserted: changes > 0, evicted: evicted, expired: 0)
        }
    }

    /// Remove the oldest evictable row from a bucket, record an evicted
    /// tombstone, and delete the row. Returns false when the bucket is empty.
    private func evictOldestInboxRow(
        routingID: String,
        quarantined: Bool,
        sender: String?,
        nowMs: Int64
    ) throws -> Bool {
        var sql = "SELECT seq, envelope_id, sender, expires_at FROM inbox WHERE recipient = ? AND quarantined = ? AND expires_at > ?"
        var params: [SQLValue] = [.text(routingID), .int(quarantined ? 1 : 0), .int(nowMs)]
        if let sender {
            sql += " AND sender = ?"
            params.append(.text(sender))
        }
        sql += " ORDER BY expires_at ASC, seq ASC LIMIT 1"
        guard let row = try query(sql, params, { ($0.int(0), $0.text(1), $0.text(2), $0.int(3)) }).first else {
            return false
        }
        try run(
            "INSERT OR REPLACE INTO inbox_status(recipient, envelope_id, sender, state, removed_at, expires_at) VALUES(?, ?, ?, ?, ?, ?)",
            [.text(routingID), .text(row.1), .text(row.2), .text(InboxTombstoneState.evicted.rawValue), .int(nowMs), .int(row.3)]
        )
        try run("DELETE FROM inbox WHERE seq = ?", [.int(row.0)])
        return true
    }

    func inboxCount(routingID: String, nowMs: Int64) throws -> Int64 {
        try scalarInt("SELECT COUNT(*) FROM inbox WHERE recipient = ? AND expires_at > ?", [.text(routingID), .int(nowMs)])
    }

    /// Un-expired rows after `afterSeq` in arrival order. Rows that fail to
    /// decode are deleted on sight — one bad row must never wedge an inbox.
    func inboxRows(routingID: String, afterSeq: Int64, limit: Int, nowMs: Int64) throws -> [InboxRow] {
        var sql = "SELECT seq, payload, enqueued_at FROM inbox WHERE recipient = ? AND seq > ? AND expires_at > ? ORDER BY seq"
        var params: [SQLValue] = [.text(routingID), .int(afterSeq), .int(nowMs)]
        if limit > 0 {
            sql += " LIMIT ?"
            params.append(.int(Int64(limit)))
        }
        let rows = try query(sql, params) { (seq: $0.int(0), payload: $0.blob(1), enqueued: $0.int(2)) }
        var out: [InboxRow] = []
        var corrupt: [Int64] = []
        for row in rows {
            if let envelope = try? Envelope.decode(row.payload) {
                out.append(InboxRow(seq: row.seq, envelope: envelope, enqueuedAt: row.enqueued))
            } else {
                corrupt.append(row.seq)
            }
        }
        for seq in corrupt {
            try run("DELETE FROM inbox WHERE seq = ?", [.int(seq)])
        }
        return out
    }

    /// Delete ack'd envelope rows, recording tombstones so the sender can
    /// still ask `relayStatus` and get "acked" instead of "unknown".
    func deleteInbox(routingID: String, envelopeIDs: [String]) throws -> Int {
        guard !envelopeIDs.isEmpty else { return 0 }
        return try transaction {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            var removed = 0
            for start in stride(from: 0, to: envelopeIDs.count, by: 500) {
                let slice = Array(envelopeIDs[start..<min(start + 500, envelopeIDs.count)])
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let rows = try query(
                    "SELECT envelope_id, sender, expires_at FROM inbox WHERE recipient = ? AND envelope_id IN (\(placeholders))",
                    [.text(routingID)] + slice.map { .text($0) }
                ) { ($0.text(0), $0.text(1), $0.int(2)) }
                for row in rows {
                    try run(
                        "INSERT OR REPLACE INTO inbox_status(recipient, envelope_id, sender, state, removed_at, expires_at) VALUES(?, ?, ?, ?, ?, ?)",
                        [.text(routingID), .text(row.0), .text(row.1), .text(InboxTombstoneState.acked.rawValue), .int(nowMs), .int(row.2)]
                    )
                }
                try run(
                    "DELETE FROM inbox WHERE recipient = ? AND envelope_id IN (\(placeholders))",
                    [.text(routingID)] + slice.map { .text($0) }
                )
                removed += changes
            }
            return removed
        }
    }

    /// Drop everything past its own expiry and everything enqueued before
    /// `cutoffMs`. Batched so one sweep never holds the writer for long, and
    /// records expired tombstones for sender status queries.
    func purgeInbox(nowMs: Int64, cutoffMs: Int64) throws -> Int {
        var removed = 0
        while true {
            let rows = try query(
                "SELECT recipient, seq, envelope_id, sender, expires_at FROM inbox WHERE expires_at <= ? OR enqueued_at < ? LIMIT 1000",
                [.int(nowMs), .int(cutoffMs)]
            ) { (recipient: $0.text(0), seq: $0.int(1), id: $0.text(2), sender: $0.text(3), expires: $0.int(4)) }
            if rows.isEmpty { break }
            try transaction {
                for row in rows {
                    try run(
                        "INSERT OR REPLACE INTO inbox_status(recipient, envelope_id, sender, state, removed_at, expires_at) VALUES(?, ?, ?, ?, ?, ?)",
                        [.text(row.recipient), .text(row.id), .text(row.sender), .text(InboxTombstoneState.expired.rawValue), .int(nowMs), .int(row.expires)]
                    )
                }
                let placeholders = Array(repeating: "?", count: rows.count).joined(separator: ",")
                try run(
                    "DELETE FROM inbox WHERE seq IN (\(placeholders))",
                    rows.map { .int($0.seq) }
                )
            }
            removed += rows.count
            if rows.count < 1000 { break }
        }
        return removed
    }

    func deleteInboxFrom(recipient: String, senders: [String]) throws -> Int {
        guard !senders.isEmpty else { return 0 }
        return try transaction {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let placeholders = Array(repeating: "?", count: senders.count).joined(separator: ",")
            let params: [SQLValue] = [.text(recipient)] + senders.map { .text($0) }
            let rows = try query(
                "SELECT envelope_id, sender, expires_at FROM inbox WHERE recipient = ? AND sender IN (\(placeholders))",
                params
            ) { ($0.text(0), $0.text(1), $0.int(2)) }
            for row in rows {
                try run(
                    "INSERT OR REPLACE INTO inbox_status(recipient, envelope_id, sender, state, removed_at, expires_at) VALUES(?, ?, ?, ?, ?, ?)",
                    [.text(recipient), .text(row.0), .text(row.1), .text(InboxTombstoneState.evicted.rawValue), .int(nowMs), .int(row.2)]
                )
            }
            try run(
                "DELETE FROM inbox WHERE recipient = ? AND sender IN (\(placeholders))",
                params
            )
            return rows.count
        }
    }

    /// Purge old status tombstones (retention window).
    func purgeInboxStatus(olderThanMs: Int64) throws -> Int {
        try run("DELETE FROM inbox_status WHERE removed_at < ?", [.int(olderThanMs)])
        return changes
    }

    /// True while the exact envelope row is still queued (not acked, not expired).
    func inboxContains(routingID: String, envelopeID: String, nowMs: Int64) -> Bool {
        ((try? scalarInt(
            "SELECT COUNT(*) FROM inbox WHERE recipient = ? AND envelope_id = ? AND expires_at > ?",
            [.text(routingID), .text(envelopeID), .int(nowMs)]
        )) ?? 0) > 0
    }

    /// True while an un-expired `.call` envelope is waiting (it may still ring).
    func inboxHasPendingCall(routingID: String, nowMs: Int64) -> Bool {
        ((try? scalarInt(
            "SELECT COUNT(*) FROM inbox WHERE recipient = ? AND type = 'call' AND expires_at > ?",
            [.text(routingID), .int(nowMs)]
        )) ?? 0) > 0
    }

    func inboxDepths(limit: Int) throws -> [(routingID: String, count: Int)] {
        try query("SELECT recipient, COUNT(*) FROM inbox GROUP BY recipient ORDER BY COUNT(*) DESC LIMIT ?", [.int(Int64(limit))]) {
            (routingID: $0.text(0), count: Int($0.int(1)))
        }
    }

    func inboxTotalDepth(nowMs: Int64) throws -> Int {
        Int(try scalarInt("SELECT COUNT(*) FROM inbox WHERE expires_at > ?", [.int(nowMs)]))
    }

    func inboxBytes() throws -> Int64 {
        try scalarInt("SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM inbox")
    }

    /// Sender's view of its queued/removed envelopes: only rows whose stored
    /// sender matches the authenticated identity are answered.
    func inboxStatus(ids: [String], sender: String, nowMs: Int64) throws -> [RelayStatusResult] {
        var results: [RelayStatusResult] = []
        for id in ids.prefix(500) {
            if let row = try query(
                "SELECT expires_at FROM inbox WHERE envelope_id = ? AND sender = ? LIMIT 1",
                [.text(id), .text(sender)]
            ) { ($0.int(0)) }.first {
                results.append(RelayStatusResult(
                    id: id,
                    state: row > nowMs ? .queued : .expired,
                    expiresAtMs: row
                ))
                continue
            }
            if let row = try query(
                "SELECT state, expires_at FROM inbox_status WHERE envelope_id = ? AND sender = ? ORDER BY removed_at DESC LIMIT 1",
                [.text(id), .text(sender)]
            ) { ($0.text(0), $0.optionalInt(1)) }.first {
                let state = RelayDeliveryState(rawValue: row.0) ?? .unknown
                results.append(RelayStatusResult(id: id, state: state, expiresAtMs: row.1))
                continue
            }
            results.append(RelayStatusResult(id: id, state: .unknown))
        }
        return results
    }

    /// Admin inspection of one inbox: counts, bytes, per-sender breakdown,
    /// quarantine count and oldest row age.
    func inboxAdminSummary(routingID: String, nowMs: Int64) throws -> InboxAdminSummary {
        let total = Int(try inboxCount(routingID: routingID, nowMs: nowMs))
        let bytes = try scalarInt(
            "SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM inbox WHERE recipient = ? AND expires_at > ?",
            [.text(routingID), .int(nowMs)]
        )
        let quarantined = Int(try scalarInt(
            "SELECT COUNT(*) FROM inbox WHERE recipient = ? AND expires_at > ? AND quarantined = 1",
            [.text(routingID), .int(nowMs)]
        ))
        let oldestMs = try query(
            "SELECT MIN(enqueued_at) FROM inbox WHERE recipient = ? AND expires_at > ?",
            [.text(routingID), .int(nowMs)]
        ) { $0.optionalInt(0) }.first ?? nil
        let bySender = try query(
            "SELECT sender, COUNT(*) FROM inbox WHERE recipient = ? AND expires_at > ? GROUP BY sender ORDER BY COUNT(*) DESC LIMIT 20",
            [.text(routingID), .int(nowMs)]
        ) { InboxSenderCount(sender: $0.text(0), count: Int($0.int(1))) }
        return InboxAdminSummary(
            routingID: routingID,
            count: total,
            bytes: bytes,
            quarantined: quarantined,
            oldestAgeSeconds: oldestMs.map { max(0, Double(nowMs - $0) / 1000) },
            bySender: bySender
        )
    }
}

// MARK: - Registrations

extension RelayDatabase {
    func upsertRegistration(routingID: String, pub: String, now: Date) throws {
        try run("""
            INSERT INTO registrations(routing_id, pub, first_seen, last_seen, daily_count, daily_day)
            VALUES(?, ?, ?, ?, 0, ?)
            ON CONFLICT(routing_id) DO UPDATE SET
                pub = excluded.pub,
                last_seen = excluded.last_seen
            """, [
                .text(routingID), .text(pub),
                .real(now.timeIntervalSince1970), .real(now.timeIntervalSince1970),
                .text(RelayDatabase.dayString(now)),
            ])
    }

    func registration(routingID: String) throws -> RegistrationRecord? {
        try query("SELECT routing_id, pub, first_seen, last_seen, daily_count, daily_day FROM registrations WHERE routing_id = ?", [.text(routingID)]) {
            RegistrationRecord(
                routingID: $0.text(0),
                pub: $0.text(1),
                firstSeen: Date(timeIntervalSince1970: $0.double(2)),
                lastSeen: Date(timeIntervalSince1970: $0.double(3)),
                dailyMessageCount: Int($0.int(4)),
                dailyMessageDay: $0.text(5)
            )
        }.first
    }

    func registrationCount() throws -> Int {
        Int(try scalarInt("SELECT COUNT(*) FROM registrations"))
    }

    func updateRegistrationCounter(routingID: String, count: Int, day: String, now: Date) throws {
        try run(
            "UPDATE registrations SET daily_count = ?, daily_day = ?, last_seen = ? WHERE routing_id = ?",
            [.int(Int64(count)), .text(day), .real(now.timeIntervalSince1970), .text(routingID)]
        )
    }

    func deleteRegistration(routingID: String) throws -> Bool {
        try run("DELETE FROM registrations WHERE routing_id = ?", [.text(routingID)])
        return changes > 0
    }

    static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

// MARK: - Blocks, allowlists, bans and shadow bans

extension RelayDatabase {
    func insertBlocks(recipient: String, senders: [String], now: Date) throws {
        for sender in senders {
            try run(
                "INSERT OR IGNORE INTO blocks(recipient, sender, created_at) VALUES(?, ?, ?)",
                [.text(recipient), .text(sender), .real(now.timeIntervalSince1970)]
            )
        }
    }

    func deleteBlocks(recipient: String, senders: [String]) throws -> Int {
        guard !senders.isEmpty else { return 0 }
        var removed = 0
        for sender in senders {
            try run("DELETE FROM blocks WHERE recipient = ? AND sender = ?", [.text(recipient), .text(sender)])
            removed += changes
        }
        return removed
    }

    func blockedSenders(recipient: String) throws -> [String] {
        try query("SELECT sender FROM blocks WHERE recipient = ? ORDER BY sender", [.text(recipient)]) { $0.text(0) }
    }

    func blockCount() throws -> Int {
        Int(try scalarInt("SELECT COUNT(*) FROM blocks"))
    }

    // Allowlist (for the unknown-sender quarantine gate).

    func insertAllows(recipient: String, senders: [String], now: Date) throws {
        for sender in senders {
            try run(
                "INSERT OR IGNORE INTO allows(recipient, sender, created_at) VALUES(?, ?, ?)",
                [.text(recipient), .text(sender), .real(now.timeIntervalSince1970)]
            )
        }
    }

    func markAllowSync(recipient: String, now: Date) throws {
        try run(
            "INSERT INTO allow_sync(recipient, synced_at) VALUES(?, ?) ON CONFLICT(recipient) DO UPDATE SET synced_at = excluded.synced_at",
            [.text(recipient), .real(now.timeIntervalSince1970)]
        )
    }

    func deleteAllows(recipient: String, senders: [String]) throws -> Int {
        guard !senders.isEmpty else { return 0 }
        var removed = 0
        for sender in senders {
            try run("DELETE FROM allows WHERE recipient = ? AND sender = ?", [.text(recipient), .text(sender)])
            removed += changes
        }
        return removed
    }

    /// nil = recipient never synced an allowlist (gate inactive for them).
    func allowedSenders(recipient: String) throws -> [String]? {
        guard try scalarInt("SELECT COUNT(*) FROM allow_sync WHERE recipient = ?", [.text(recipient)]) > 0 else {
            return nil
        }
        return try query("SELECT sender FROM allows WHERE recipient = ? ORDER BY sender", [.text(recipient)]) { $0.text(0) }
    }

    func allowlistSyncedCount() throws -> Int {
        Int(try scalarInt("SELECT COUNT(*) FROM allow_sync"))
    }

    func insertBan(routingID: String, reason: String, now: Date, expiresAt: Date? = nil) throws {
        try run("""
            INSERT INTO bans(routing_id, created_at, reason, expires_at) VALUES(?, ?, ?, ?)
            ON CONFLICT(routing_id) DO UPDATE SET
                reason = excluded.reason,
                created_at = excluded.created_at,
                expires_at = excluded.expires_at
            """, [
                .text(routingID), .real(now.timeIntervalSince1970), .text(reason),
                expiresAt.map { .real($0.timeIntervalSince1970) } ?? .null,
            ])
    }

    func deleteBan(routingID: String) throws -> Bool {
        try run("DELETE FROM bans WHERE routing_id = ?", [.text(routingID)])
        return changes > 0
    }

    func bans() throws -> [BanRecord] {
        try query("SELECT routing_id, reason, created_at, expires_at FROM bans ORDER BY created_at DESC") {
            BanRecord(
                routingID: $0.text(0),
                reason: $0.text(1),
                createdAt: Date(timeIntervalSince1970: $0.double(2)),
                expiresAt: $0.optionalDouble(3).map { Date(timeIntervalSince1970: $0) }
            )
        }
    }

    func purgeExpiredBans(now: Date) throws -> Int {
        try run(
            "DELETE FROM bans WHERE expires_at IS NOT NULL AND expires_at <= ?",
            [.real(now.timeIntervalSince1970)]
        )
        return changes
    }

    // Shadow bans (operator accept-and-drop).

    func insertShadowBan(routingID: String, reason: String, now: Date) throws {
        try run(
            "INSERT INTO shadow_bans(routing_id, reason, created_at) VALUES(?, ?, ?) ON CONFLICT(routing_id) DO UPDATE SET reason = excluded.reason",
            [.text(routingID), .text(reason), .real(now.timeIntervalSince1970)]
        )
    }

    func deleteShadowBan(routingID: String) throws -> Bool {
        try run("DELETE FROM shadow_bans WHERE routing_id = ?", [.text(routingID)])
        return changes > 0
    }

    func shadowBans() throws -> [BanRecord] {
        try query("SELECT routing_id, reason, created_at FROM shadow_bans ORDER BY created_at DESC") {
            BanRecord(routingID: $0.text(0), reason: $0.text(1), createdAt: Date(timeIntervalSince1970: $0.double(2)), expiresAt: nil)
        }
    }
}

// MARK: - Blobs

extension RelayDatabase {
    func blobRecord(id: String) throws -> BlobRecord? {
        try query("""
            SELECT id, owner, size, created_at, first_fetched_at, fetched_count,
                   recipient, sha256, expires_at, one_shot
            FROM blobs WHERE id = ?
            """, [.text(id)]) {
            BlobRecord(
                id: $0.text(0),
                owner: $0.optionalText(1),
                size: Int($0.int(2)),
                createdAt: Date(timeIntervalSince1970: $0.double(3)),
                firstFetchedAt: $0.optionalDouble(4).map { Date(timeIntervalSince1970: $0) },
                fetchedCount: Int($0.int(5)),
                recipient: $0.optionalText(6),
                sha256: $0.optionalText(7),
                expiresAt: $0.optionalDouble(8).map { Date(timeIntervalSince1970: $0) },
                oneShot: $0.bool(9)
            )
        }.first
    }

    func blobBytesUsed(owner: String) throws -> Int64 {
        try scalarInt("SELECT COALESCE(SUM(size), 0) FROM blobs WHERE owner = ?", [.text(owner)])
    }

    func blobTotalBytes() throws -> Int64 {
        try scalarInt("SELECT COALESCE(SUM(size), 0) FROM blobs")
    }

    func upsertBlob(
        id: String,
        owner: String?,
        size: Int,
        now: Date,
        recipient: String? = nil,
        sha256: String? = nil,
        expiresAt: Date? = nil,
        oneShot: Bool = false
    ) throws {
        try run("""
            INSERT INTO blobs(id, owner, size, created_at, first_fetched_at, fetched_count, recipient, sha256, expires_at, one_shot)
            VALUES(?, ?, ?, ?, NULL, 0, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                owner = excluded.owner,
                size = excluded.size,
                created_at = excluded.created_at,
                first_fetched_at = NULL,
                fetched_count = 0,
                recipient = excluded.recipient,
                sha256 = excluded.sha256,
                expires_at = excluded.expires_at,
                one_shot = excluded.one_shot
            """, [
                .text(id), owner.map { .text($0) } ?? .null, .int(Int64(size)), .real(now.timeIntervalSince1970),
                recipient.map { .text($0) } ?? .null, sha256.map { .text($0) } ?? .null,
                expiresAt.map { .real($0.timeIntervalSince1970) } ?? .null,
                .int(oneShot ? 1 : 0),
            ])
    }

    /// Record a download; returns the updated row.
    func blobMarkFetched(id: String, now: Date) throws -> BlobRecord? {
        try run("""
            UPDATE blobs SET
                first_fetched_at = COALESCE(first_fetched_at, ?),
                fetched_count = fetched_count + 1
            WHERE id = ?
            """, [.real(now.timeIntervalSince1970), .text(id)])
        return try blobRecord(id: id)
    }

    func deleteBlob(id: String) throws -> Bool {
        try run("DELETE FROM blobs WHERE id = ?", [.text(id)])
        return changes > 0
    }

    func expiredBlobs(
        cutoffSeconds: Double,
        deleteAfterFetchSeconds: Int,
        now: Date,
        oneShotGraceSeconds: Int = 0
    ) throws -> [String] {
        var clauses = ["created_at < ?"]
        var params: [SQLValue] = [.real(cutoffSeconds)]
        clauses.append("(expires_at IS NOT NULL AND expires_at <= ?)")
        params.append(.real(now.timeIntervalSince1970))
        if deleteAfterFetchSeconds > 0 {
            clauses.append("(first_fetched_at IS NOT NULL AND first_fetched_at < ?)")
            params.append(.real(now.timeIntervalSince1970 - Double(deleteAfterFetchSeconds)))
        }
        if oneShotGraceSeconds > 0 {
            clauses.append("(one_shot = 1 AND first_fetched_at IS NOT NULL AND first_fetched_at < ?)")
            params.append(.real(now.timeIntervalSince1970 - Double(oneShotGraceSeconds)))
        }
        let sql = "SELECT id FROM blobs WHERE " + clauses.joined(separator: " OR ")
        return try query(sql, params) { $0.text(0) }
    }
}

// MARK: - Push prefs, reports, cards, audit

extension RelayDatabase {
    func upsertPushPrefs(recipient: String, alertPush: Bool, mutedJSON: String, now: Date) throws {
        try run("""
            INSERT INTO push_prefs(recipient, alert_push, muted_conversations, updated_at) VALUES(?, ?, ?, ?)
            ON CONFLICT(recipient) DO UPDATE SET
                alert_push = excluded.alert_push,
                muted_conversations = excluded.muted_conversations,
                updated_at = excluded.updated_at
            """, [.text(recipient), .int(alertPush ? 1 : 0), .text(mutedJSON), .real(now.timeIntervalSince1970)])
    }

    func pushPrefs(recipient: String) throws -> (alertPush: Bool, mutedConversations: String)? {
        try query("SELECT alert_push, muted_conversations FROM push_prefs WHERE recipient = ?", [.text(recipient)]) {
            ($0.bool(0), $0.text(1))
        }.first
    }

    func insertReport(
        id: String,
        reporter: String,
        accused: String,
        messageIDsJSON: String,
        reason: String?,
        now: Date
    ) throws {
        try run("""
            INSERT INTO reports(id, reporter, accused, message_ids, reason, created_at, status)
            VALUES(?, ?, ?, ?, ?, ?, 'open')
            """, [
                .text(id), .text(reporter), .text(accused), .text(messageIDsJSON),
                reason.map { .text($0) } ?? .null, .real(now.timeIntervalSince1970),
            ])
    }

    func reports(status: String?, limit: Int) throws -> [ReportRecord] {
        var sql = "SELECT id, reporter, accused, message_ids, reason, created_at, status, resolved_at FROM reports"
        var params: [SQLValue] = []
        if let status {
            sql += " WHERE status = ?"
            params.append(.text(status))
        }
        sql += " ORDER BY created_at DESC LIMIT ?"
        params.append(.int(Int64(limit)))
        return try query(sql, params) {
            ReportRecord(
                id: $0.text(0),
                reporter: $0.text(1),
                accused: $0.text(2),
                messageIDs: (try? JSONDecoder().decode([String].self, from: Data($0.text(3).utf8))) ?? [],
                reason: $0.optionalText(4),
                createdAt: Date(timeIntervalSince1970: $0.double(5)),
                status: $0.text(6),
                resolvedAt: $0.optionalDouble(7).map { Date(timeIntervalSince1970: $0) }
            )
        }
    }

    func report(id: String) throws -> ReportRecord? {
        try reports(status: nil, limit: 100_000).first(where: { $0.id == id })
    }

    func resolveReport(id: String, status: String, now: Date) throws -> Bool {
        try run(
            "UPDATE reports SET status = ?, resolved_at = ? WHERE id = ?",
            [.text(status), .real(now.timeIntervalSince1970), .text(id)]
        )
        return changes > 0
    }

    func openReportCount() throws -> Int {
        Int(try scalarInt("SELECT COUNT(*) FROM reports WHERE status = 'open'"))
    }

    func upsertCard(routingID: String, body: Data, now: Date) throws {
        try run("""
            INSERT INTO cards(routing_id, body, updated_at) VALUES(?, ?, ?)
            ON CONFLICT(routing_id) DO UPDATE SET body = excluded.body, updated_at = excluded.updated_at
            """, [.text(routingID), .blob(body), .real(now.timeIntervalSince1970)])
    }

    func card(routingID: String) throws -> Data? {
        try query("SELECT body FROM cards WHERE routing_id = ?", [.text(routingID)]) { $0.blob(0) }.first
    }

    func deleteCard(routingID: String) throws -> Bool {
        try run("DELETE FROM cards WHERE routing_id = ?", [.text(routingID)])
        return changes > 0
    }

    func insertAudit(action: String, target: String, detail: String, actor: String, now: Date) throws {
        try run(
            "INSERT INTO audit_log(action, target, detail, actor, created_at) VALUES(?, ?, ?, ?, ?)",
            [.text(action), .text(target), .text(detail), .text(actor), .real(now.timeIntervalSince1970)]
        )
    }

    func auditEntries(limit: Int) throws -> [AuditRecord] {
        try query(
            "SELECT id, action, target, detail, actor, created_at FROM audit_log ORDER BY id DESC LIMIT ?",
            [.int(Int64(limit))]
        ) {
            AuditRecord(
                id: $0.int(0),
                action: $0.text(1),
                target: $0.text(2),
                detail: $0.text(3),
                actor: $0.text(4),
                createdAt: Date(timeIntervalSince1970: $0.double(5))
            )
        }
    }
}


// MARK: - Per-identity quota overrides

extension RelayDatabase {
    func upsertQuotaOverride(_ record: QuotaOverrideRecord, now: Date) throws {
        try run("""
            INSERT INTO quota_overrides(routing_id, max_inbox, max_inbox_bytes, max_per_sender, daily_message_limit, updated_at)
            VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(routing_id) DO UPDATE SET
                max_inbox = excluded.max_inbox,
                max_inbox_bytes = excluded.max_inbox_bytes,
                max_per_sender = excluded.max_per_sender,
                daily_message_limit = excluded.daily_message_limit,
                updated_at = excluded.updated_at
            """, [
                .text(record.routingID),
                record.maxInbox.map { .int(Int64($0)) } ?? .null,
                record.maxInboxBytes.map { .int($0) } ?? .null,
                record.maxPerSenderUnacked.map { .int(Int64($0)) } ?? .null,
                record.dailyMessageLimit.map { .int(Int64($0)) } ?? .null,
                .real(now.timeIntervalSince1970),
            ])
    }

    func deleteQuotaOverride(routingID: String) throws -> Bool {
        try run("DELETE FROM quota_overrides WHERE routing_id = ?", [.text(routingID)])
        return changes > 0
    }

    func quotaOverride(routingID: String) throws -> QuotaOverrideRecord? {
        try query("""
            SELECT routing_id, max_inbox, max_inbox_bytes, max_per_sender, daily_message_limit, updated_at
            FROM quota_overrides WHERE routing_id = ?
            """, [.text(routingID)]) { row in
            QuotaOverrideRecord(
                routingID: row.text(0),
                maxInbox: row.optionalInt(1).map(Int.init),
                maxInboxBytes: row.optionalInt(2),
                maxPerSenderUnacked: row.optionalInt(3).map(Int.init),
                dailyMessageLimit: row.optionalInt(4).map(Int.init),
                updatedAt: Date(timeIntervalSince1970: row.double(5))
            )
        }.first
    }

    func quotaOverrides() throws -> [QuotaOverrideRecord] {
        try query("""
            SELECT routing_id, max_inbox, max_inbox_bytes, max_per_sender, daily_message_limit, updated_at
            FROM quota_overrides ORDER BY routing_id
            """) { row in
            QuotaOverrideRecord(
                routingID: row.text(0),
                maxInbox: row.optionalInt(1).map(Int.init),
                maxInboxBytes: row.optionalInt(2),
                maxPerSenderUnacked: row.optionalInt(3).map(Int.init),
                dailyMessageLimit: row.optionalInt(4).map(Int.init),
                updatedAt: Date(timeIntervalSince1970: row.double(5))
            )
        }
    }
}
