import Foundation
import MeshCore

/// Store-and-forward inboxes (PLAN §7), backed by the relay's SQLite database.
///
/// Every routed envelope is committed here before anything else happens and
/// REMAINS queued until the recipient acks it by envelope id. Each row carries
/// its own expiry: the general TTL for messages, a much shorter one for `.call`
/// envelopes, which can only ever be a stale ring once they age out.
///
/// Fetch pages are cursor-based: a page is `seq > cursor ORDER BY seq LIMIT n`,
/// so a client that asks for the next page before its acks land gets the
/// FOLLOWING envelopes, not the same head again (the pre-cursor relay
/// re-streamed the un-acked head on every fetch).
public struct InboxStore: Sendable {
    private let db: RelayDatabase
    private let dataDir: URL
    private let minFreeBytes: Int64
    private let defaultTTLMs: Int64

    /// Open the shared database at `<dataDir>/relay.db`.
    public init(dataDir: URL) throws {
        self.init(
            database: try RelayDatabase(path: dataDir.appendingPathComponent(RelayDatabase.fileName).path, legacyDataDir: dataDir),
            dataDir: dataDir
        )
    }

    public init(database: RelayDatabase, dataDir: URL, minFreeBytes: Int64 = 0, defaultTTLDays: Int = 7) {
        self.db = database
        self.dataDir = dataDir
        self.minFreeBytes = minFreeBytes
        self.defaultTTLMs = Int64(defaultTTLDays) * 86_400_000
    }

    // MARK: Queue operations

    /// Queue an envelope for `routingID`.
    ///
    /// Idempotent per (routingID, envelope id): a retry that races the first
    /// delivery inserts nothing and returns `false`, so at-least-once sender
    /// retries can never duplicate a stored envelope (PLAN-v5 §4.2).
    ///
    /// Throws `.quotaExceeded` when the inbox already holds `maxInbox`
    /// envelopes under the `.rejectNew` policy, and `.storageFull` when the
    /// volume is below the free-space watermark.
    @discardableResult
    public func enqueue(
        routingID: String,
        envelope: Envelope,
        maxInbox: Int,
        at now: Date = Date(),
        ttl: TimeInterval? = nil,
        eviction: InboxEvictionPolicy = .rejectNew,
        maxInboxBytes: Int64 = .max,
        maxPerSender: Int = .max,
        quarantined: Bool = false
    ) async throws -> Bool {
        try await enqueueDetailed(
            routingID: routingID,
            envelope: envelope,
            maxInbox: maxInbox,
            at: now,
            ttl: ttl,
            eviction: eviction,
            maxInboxBytes: maxInboxBytes,
            maxPerSender: maxPerSender,
            quarantined: quarantined
        ).inserted
    }

    /// Same as `enqueue`, returning how many rows were evicted/expired for
    /// observability. Idempotent duplicate/envelopes already acked return
    /// `inserted == false`.
    @discardableResult
    public func enqueueDetailed(
        routingID: String,
        envelope: Envelope,
        maxInbox: Int,
        at now: Date = Date(),
        ttl: TimeInterval? = nil,
        eviction: InboxEvictionPolicy = .rejectNew,
        maxInboxBytes: Int64 = .max,
        maxPerSender: Int = .max,
        quarantined: Bool = false
    ) async throws -> InboxEnqueueOutcome {
        if minFreeBytes > 0, let available = DiskSpace.available(at: dataDir.path), available < minFreeBytes {
            throw InboxError.storageFull
        }
        let nowMs = Self.milliseconds(now)
        let ttlMs = ttl.map { Int64($0 * 1000) } ?? defaultTTLMs
        return try await db.enqueueInbox(
            routingID: routingID,
            envelope: envelope,
            maxInbox: maxInbox,
            nowMs: nowMs,
            ttlMs: ttlMs,
            eviction: eviction,
            maxInboxBytes: maxInboxBytes,
            maxPerSender: maxPerSender,
            quarantined: quarantined
        )
    }

    /// Every queued (un-expired) envelope for this identity, oldest first.
    /// They REMAIN queued until acked (PLAN §7 fetch-then-ack pull model).
    public func fetchAll(routingID: String, at now: Date = Date()) async -> [Envelope] {
        let rows = (try? await db.inboxRows(routingID: routingID, afterSeq: 0, limit: 0, nowMs: Self.milliseconds(now))) ?? []
        return rows.map(\.envelope)
    }

    /// The page after `cursor` (nil = from the start). A `limit` of 0 or less
    /// means everything.
    public func fetchPage(routingID: String, limit: Int, cursor: String? = nil, at now: Date = Date()) async throws -> InboxPage {
        let afterSeq = Self.decodeCursor(cursor)
        let nowMs = Self.milliseconds(now)
        let rows = try await db.inboxRows(routingID: routingID, afterSeq: afterSeq, limit: limit, nowMs: nowMs)
        let lastSeq = rows.last?.seq ?? afterSeq
        let remaining = limit > 0
            ? Int(try await db.inboxCount(after: lastSeq, routingID: routingID, nowMs: nowMs))
            : 0
        let oldestAge = rows.first.map { max(0, nowMs - $0.enqueuedAt) }
        return InboxPage(
            envelopes: rows.map(\.envelope),
            nextCursor: remaining > 0 ? Self.encodeCursor(lastSeq) : nil,
            remaining: remaining,
            oldestAgeMs: oldestAge
        )
    }

    /// Delete one queued envelope by envelope id. Returns whether it existed.
    @discardableResult
    public func ack(routingID: String, envelopeID: String) async -> Bool {
        await ack(routingID: routingID, envelopeIDs: [envelopeID]) > 0
    }

    /// Delete queued envelopes by id (batched ack). Returns how many existed.
    @discardableResult
    public func ack(routingID: String, envelopeIDs: [String]) async -> Int {
        (try? await db.deleteInbox(routingID: routingID, envelopeIDs: envelopeIDs)) ?? 0
    }

    /// Queued (un-expired) envelopes for this identity.
    public func count(routingID: String, at now: Date = Date()) async -> Int {
        Int((try? await db.inboxCount(routingID: routingID, nowMs: Self.milliseconds(now))) ?? 0)
    }

    /// True while this envelope is still queued (not acked, not expired) —
    /// the confirmation the call-push fallback waits on.
    public func contains(routingID: String, envelopeID: String, at now: Date = Date()) async -> Bool {
        await db.inboxContains(routingID: routingID, envelopeID: envelopeID, nowMs: Self.milliseconds(now))
    }

    // MARK: Expiry

    /// Sweep: drop everything past its own expiry, and everything enqueued
    /// before `cutoff` (the legacy whole-store TTL semantics). Returns the
    /// number removed.
    @discardableResult
    public func purge(before cutoff: Date, at now: Date = Date()) async -> Int {
        (try? await db.purgeInbox(nowMs: Self.milliseconds(now), cutoffMs: Self.milliseconds(cutoff))) ?? 0
    }

    /// Remove everything queued for `recipient` from the given senders —
    /// used when a block comes in, so mail the app would only have dropped
    /// stops taking up inbox slots immediately.
    @discardableResult
    public func deleteFrom(recipient: String, senders: [String]) async -> Int {
        (try? await db.deleteInboxFrom(recipient: recipient, senders: senders)) ?? 0
    }

    /// Which wake-up pending mail warrants: `.voip` while an un-expired call
    /// envelope is waiting (it may still ring), `.alert` otherwise.
    public func pendingKind(routingID: String, at now: Date = Date()) async -> PushNotifyKind {
        await db.inboxHasPendingCall(routingID: routingID, nowMs: Self.milliseconds(now)) ? .voip : .alert
    }

    /// Sender-scoped status of envelope ids (queued / acked / expired / evicted / unknown).
    public func status(ids: [String], sender: String, at now: Date = Date()) async -> [RelayStatusResult] {
        (try? await db.inboxStatus(ids: ids, sender: sender, nowMs: Self.milliseconds(now))) ?? []
    }

    /// Drop tombstones older than `cutoff` (status retention sweep).
    @discardableResult
    public func purgeStatus(before cutoff: Date) async -> Int {
        (try? await db.purgeInboxStatus(olderThanMs: Self.milliseconds(cutoff))) ?? 0
    }

    /// Admin inspection of one inbox.
    public func adminSummary(routingID: String, at now: Date = Date()) async -> InboxAdminSummary? {
        try? await db.inboxAdminSummary(routingID: routingID, nowMs: Self.milliseconds(now))
    }

    // MARK: Observability

    /// Deepest inboxes, for `/admin/stats`.
    public func depths(limit: Int = 25) async -> [(routingID: String, count: Int)] {
        (try? await db.inboxDepths(limit: limit)) ?? []
    }

    public func totalDepth(at now: Date = Date()) async -> Int {
        (try? await db.inboxTotalDepth(nowMs: Self.milliseconds(now))) ?? 0
    }

    public func storedBytes() async -> Int64 {
        (try? await db.inboxBytes()) ?? 0
    }

    // MARK: Internals

    /// Opaque cursor = the last streamed row's arrival sequence.
    static func encodeCursor(_ seq: Int64) -> String { "c:\(seq)" }

    static func decodeCursor(_ cursor: String?) -> Int64 {
        guard let cursor, cursor.hasPrefix("c:"), let seq = Int64(cursor.dropFirst(2)) else { return 0 }
        return max(0, seq)
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }
}

extension RelayDatabase {
    func inboxCount(after seq: Int64, routingID: String, nowMs: Int64) throws -> Int64 {
        try scalarInt("SELECT COUNT(*) FROM inbox WHERE recipient = ? AND seq > ? AND expires_at > ?", [.text(routingID), .int(seq), .int(nowMs)])
    }
}
