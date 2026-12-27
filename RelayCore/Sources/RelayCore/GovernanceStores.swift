import Foundation
import MeshCore

/// Admin inspection of one inbox.
public struct InboxSenderCount: Codable, Equatable, Sendable {
    public var sender: String
    public var count: Int

    public init(sender: String, count: Int) {
        self.sender = sender
        self.count = count
    }
}

public struct InboxAdminSummary: Codable, Equatable, Sendable {
    public var routingID: String
    public var count: Int
    public var bytes: Int64
    public var quarantined: Int
    public var oldestAgeSeconds: Double?
    public var bySender: [InboxSenderCount]

    public init(
        routingID: String,
        count: Int,
        bytes: Int64,
        quarantined: Int,
        oldestAgeSeconds: Double?,
        bySender: [InboxSenderCount]
    ) {
        self.routingID = routingID
        self.count = count
        self.bytes = bytes
        self.quarantined = quarantined
        self.oldestAgeSeconds = oldestAgeSeconds
        self.bySender = bySender
    }
}

public enum ReportStatus: String, Sendable {
    case open
    case resolved
    case dismissed
}

public struct ReportRecord: Codable, Equatable, Sendable {
    public var id: String
    public var reporter: String
    public var accused: String
    public var messageIDs: [String]
    public var reason: String?
    public var createdAt: Date
    public var status: String
    public var resolvedAt: Date?

    public init(
        id: String,
        reporter: String,
        accused: String,
        messageIDs: [String],
        reason: String?,
        createdAt: Date,
        status: String,
        resolvedAt: Date?
    ) {
        self.id = id
        self.reporter = reporter
        self.accused = accused
        self.messageIDs = messageIDs
        self.reason = reason
        self.createdAt = createdAt
        self.status = status
        self.resolvedAt = resolvedAt
    }
}

public struct AuditRecord: Codable, Equatable, Sendable {
    public var id: Int64
    public var action: String
    public var target: String
    public var detail: String
    public var actor: String
    public var createdAt: Date

    public init(id: Int64, action: String, target: String, detail: String, actor: String, createdAt: Date) {
        self.id = id
        self.action = action
        self.target = target
        self.detail = detail
        self.actor = actor
        self.createdAt = createdAt
    }
}

/// Recipient-controlled alert-push preferences (`relayPushPrefs`). Mail
/// queues and fetches normally; muting only suppresses APNs alert wakeups.
/// VoIP call pushes are never suppressed.
public struct PushPrefsStore: Sendable {
    private let db: RelayDatabase
    private let cache = PushPrefsCache()

    public init(database: RelayDatabase) {
        self.db = database
    }

    public func set(recipient: String, prefs: RelayPushPrefs, at now: Date = Date()) async {
        let sanitized = RelayPushPrefs(
            alertPush: prefs.alertPush,
            mutedConversations: Array(Array(Set(prefs.mutedConversations)).prefix(500)).sorted()
        )
        let sanitizedMuted = sanitized.mutedConversations.map { String($0.prefix(128)) }
        let final = RelayPushPrefs(alertPush: sanitized.alertPush, mutedConversations: sanitizedMuted)
        guard let data = try? JSONEncoder().encode(final.mutedConversations),
              let json = String(data: data, encoding: .utf8) else { return }
        try? await db.upsertPushPrefs(recipient: recipient, alertPush: final.alertPush, mutedJSON: json, now: now)
        cache.set(recipient: recipient, prefs: final)
    }

    public func prefs(for recipient: String) async -> RelayPushPrefs? {
        if let cached = cache.get(recipient) { return cached }
        guard let row = try? await db.pushPrefs(recipient: recipient) else { return nil }
        let muted = (try? JSONDecoder().decode([String].self, from: Data(row.mutedConversations.utf8))) ?? []
        let prefs = RelayPushPrefs(alertPush: row.alertPush, mutedConversations: muted)
        cache.set(recipient: recipient, prefs: prefs)
        return prefs
    }

    /// Whether an alert push should fire. `conv == nil` (aggregate offline
    /// notice) is suppressed only by the master `alertPush` switch.
    public func allowsAlert(recipient: String, conv: String?) async -> Bool {
        guard let prefs = await prefs(for: recipient) else { return true }
        guard prefs.alertPush else { return false }
        if let conv, prefs.mutedConversations.contains(conv) { return false }
        return true
    }
}

private final class PushPrefsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: RelayPushPrefs] = [:]

    func get(_ recipient: String) -> RelayPushPrefs? {
        lock.lock(); defer { lock.unlock() }
        return entries[recipient]
    }

    func set(recipient: String, prefs: RelayPushPrefs) {
        lock.lock(); defer { lock.unlock() }
        entries[recipient] = prefs
    }
}

/// Signed abuse reports (open/resolved/dismissed).
public struct ReportStore: Sendable {
    private let db: RelayDatabase

    public init(database: RelayDatabase) {
        self.db = database
    }

    @discardableResult
    public func record(
        reporter: String,
        accused: String,
        messageIDs: [String],
        reason: String?,
        at now: Date = Date()
    ) async throws -> ReportRecord {
        let id = UUID().uuidString
        let ids = Array(messageIDs.prefix(100))
        let data = try JSONEncoder().encode(ids)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedReason = (trimmedReason?.isEmpty ?? true) ? nil : String(trimmedReason!.prefix(500))
        try await db.insertReport(
            id: id,
            reporter: reporter,
            accused: accused,
            messageIDsJSON: json,
            reason: storedReason,
            now: now
        )
        return ReportRecord(
            id: id,
            reporter: reporter,
            accused: accused,
            messageIDs: ids,
            reason: storedReason,
            createdAt: now,
            status: ReportStatus.open.rawValue,
            resolvedAt: nil
        )
    }

    public func list(status: String? = nil, limit: Int = 100) async throws -> [ReportRecord] {
        try await db.reports(status: status, limit: max(1, min(limit, 500)))
    }

    @discardableResult
    public func resolve(id: String, status: ReportStatus, at now: Date = Date()) async throws -> Bool {
        try await db.resolveReport(id: id, status: status.rawValue, now: now)
    }

    public func openCount() async -> Int {
        (try? await db.openReportCount()) ?? 0
    }
}

/// Operator audit trail (bans, rotations, settings, pruning, report actions).
public struct AuditStore: Sendable {
    private let db: RelayDatabase

    public init(database: RelayDatabase) {
        self.db = database
    }

    public func record(action: String, target: String = "", detail: String = "", actor: String = "admin", at now: Date = Date()) async {
        try? await db.insertAudit(action: action, target: target, detail: detail, actor: actor, now: now)
    }

    public func list(limit: Int = 100) async -> [AuditRecord] {
        (try? await db.auditEntries(limit: max(1, min(limit, 1000)))) ?? []
    }
}

/// Hosted signed contact cards (`/card/:routingID`, short link `/c/:routingID`).
public struct CardStore: Sendable {
    private let db: RelayDatabase

    public init(database: RelayDatabase) {
        self.db = database
    }

    public func put(routingID: String, body: Data, at now: Date = Date()) async throws {
        try await db.upsertCard(routingID: routingID, body: body, now: now)
    }

    public func get(routingID: String) async -> Data? {
        try? await db.card(routingID: routingID)
    }

    public func delete(routingID: String) async -> Bool {
        (try? await db.deleteCard(routingID: routingID)) ?? false
    }
}


/// Per-identity quota override (admin). As a recipient, the first three caps
/// apply to the recipient's inbox; as a sender, `dailyMessageLimit` applies to
/// the identity's routed-message cap. Nil fields fall back to relay config.
public struct QuotaOverrideRecord: Codable, Equatable, Sendable {
    public var routingID: String
    public var maxInbox: Int?
    public var maxInboxBytes: Int64?
    public var maxPerSenderUnacked: Int?
    public var dailyMessageLimit: Int?
    public var updatedAt: Date?

    public init(
        routingID: String,
        maxInbox: Int? = nil,
        maxInboxBytes: Int64? = nil,
        maxPerSenderUnacked: Int? = nil,
        dailyMessageLimit: Int? = nil,
        updatedAt: Date? = nil
    ) {
        self.routingID = routingID
        self.maxInbox = maxInbox
        self.maxInboxBytes = maxInboxBytes
        self.maxPerSenderUnacked = maxPerSenderUnacked
        self.dailyMessageLimit = dailyMessageLimit
        self.updatedAt = updatedAt
    }
}

/// Cached per-identity quota overrides.
public struct QuotaStore: Sendable {
    private let db: RelayDatabase
    private let cache = QuotaCache()

    public init(database: RelayDatabase) {
        self.db = database
    }

    public func put(_ record: QuotaOverrideRecord, at now: Date = Date()) async throws {
        var stored = record
        stored.updatedAt = now
        try await db.upsertQuotaOverride(stored, now: now)
        cache.set(stored)
    }

    @discardableResult
    public func delete(routingID: String) async throws -> Bool {
        let removed = try await db.deleteQuotaOverride(routingID: routingID)
        cache.remove(routingID)
        return removed
    }

    public func all() async -> [QuotaOverrideRecord] {
        let records = (try? await db.quotaOverrides()) ?? []
        cache.seed(records)
        return records
    }

    public func override(for routingID: String) async -> QuotaOverrideRecord? {
        if let hit = cache.get(routingID) { return hit }
        let record = try? await db.quotaOverride(routingID: routingID)
        if let record { cache.set(record) } else { cache.setMissing(routingID) }
        return record
    }
}

private final class QuotaCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: QuotaOverrideRecord?] = [:]

    func get(_ routingID: String) -> QuotaOverrideRecord?? {
        lock.lock(); defer { lock.unlock() }
        return entries[routingID]
    }

    func set(_ record: QuotaOverrideRecord) {
        lock.lock(); defer { lock.unlock() }
        entries[record.routingID] = record
    }

    func setMissing(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        entries[routingID] = .some(nil)
    }

    func remove(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        entries.removeValue(forKey: routingID)
    }

    func seed(_ records: [QuotaOverrideRecord]) {
        lock.lock(); defer { lock.unlock() }
        entries = Dictionary(uniqueKeysWithValues: records.map { ($0.routingID, Optional($0)) })
    }
}
