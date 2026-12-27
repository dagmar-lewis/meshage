import Foundation

/// Who may not talk to whom — plus the recipient allowlist that powers the
/// unknown-sender quarantine gate, and operator shadow bans.
///
/// - **Blocks** are controlled by the *recipient* (`relayBlock` frames): mail
///   from a blocked sender is accepted-and-dropped, so the sender still sees
///   `relayReceived` and never learns it is blocked — and cannot fill the
///   inbox with mail the app would only discard.
/// - **Allowlists** are also recipient-controlled (`relayAllow` /
///   `relayUnallow`): when the relay's `unknownSenderPolicy` is `quarantine`,
///   senders not on a synced allowlist are stored in the smaller request
///   bucket.
/// - **Bans** are controlled by the *operator* (`/admin/ban`): the identity
///   can neither connect nor send. Bans may be temporary (`expiresAt`).
/// - **Shadow bans** are operator-controlled accept-and-drop: the sender gets
///   the normal `relayReceived` confirmation while nothing is stored or
///   pushed, and their socket stays open.
///
/// Lists are cached in memory after first touch; this relay is a single
/// process, so the cache cannot go stale. Expiry is checked against the
/// current time on every ban lookup.
public struct BlocklistStore: Sendable {
    private let db: RelayDatabase
    private let cache = BlockCache()

    public init(dataDir: URL) throws {
        self.init(database: try RelayDatabase(path: dataDir.appendingPathComponent(RelayDatabase.fileName).path, legacyDataDir: dataDir))
    }

    public init(database: RelayDatabase) {
        self.db = database
    }

    // MARK: Recipient blocks

    /// Block `senders` for `recipient`. Returns how many were newly blocked.
    @discardableResult
    public func block(recipient: String, senders: [String], at now: Date = Date()) async -> Int {
        let valid = senders.filter(RoutingID.isValid)
        guard !valid.isEmpty else { return 0 }
        let newlyBlocked = valid.filter { !cache.isBlocked(recipient: recipient, sender: $0) }
        try? await db.insertBlocks(recipient: recipient, senders: valid, now: now)
        cache.block(recipient: recipient, senders: valid)
        return newlyBlocked.count
    }

    /// Lift blocks. Returns how many were actually blocked.
    @discardableResult
    public func unblock(recipient: String, senders: [String]) async -> Int {
        let removed = (try? await db.deleteBlocks(recipient: recipient, senders: senders)) ?? 0
        cache.unblock(recipient: recipient, senders: senders)
        return removed
    }

    public func blocked(recipient: String) async -> [String] {
        if let known = cache.blockedList(recipient: recipient) { return known }
        let stored = (try? await db.blockedSenders(recipient: recipient)) ?? []
        cache.seed(recipient: recipient, senders: stored)
        return stored
    }

    public func isBlocked(recipient: String, sender: String) async -> Bool {
        if let known = cache.isBlockedKnown(recipient: recipient, sender: sender) { return known }
        _ = await blocked(recipient: recipient)
        return cache.isBlocked(recipient: recipient, sender: sender)
    }

    public func totalBlockCount() async -> Int {
        (try? await db.blockCount()) ?? 0
    }

    // MARK: Recipient allowlist (unknown-sender gate)

    /// Add senders to `recipient`'s allowlist and mark the list synced (an
    /// empty list still marks sync — the recipient has zero contacts).
    public func allow(recipient: String, senders: [String], at now: Date = Date()) async {
        let valid = Array(senders.filter(RoutingID.isValid).prefix(5_000))
        try? await db.markAllowSync(recipient: recipient, now: now)
        if !valid.isEmpty {
            try? await db.insertAllows(recipient: recipient, senders: valid, now: now)
        }
        cache.allow(recipient: recipient, senders: valid)
    }

    public func unallow(recipient: String, senders: [String]) async {
        let valid = senders.filter(RoutingID.isValid)
        guard !valid.isEmpty else { return }
        _ = try? await db.deleteAllows(recipient: recipient, senders: valid)
        cache.unallow(recipient: recipient, senders: valid)
    }

    public func allowedSenders(recipient: String) async -> [String] {
        if let known = cache.allowedList(recipient: recipient) { return known }
        let stored = (try? await db.allowedSenders(recipient: recipient)) ?? nil
        if let stored {
            cache.seedAllowed(recipient: recipient, senders: stored)
            return stored
        }
        return []
    }

    /// True when `sender`'s envelope should be stored in the request bucket:
    /// quarantine policy is on, the recipient has synced an allowlist, and the
    /// sender is not on it.
    public func shouldQuarantine(recipient: String, sender: String, policy: UnknownSenderPolicy) async -> Bool {
        guard policy == .quarantine else { return false }
        if let known = cache.allowState(recipient: recipient, sender: sender) {
            return known == .quarantined
        }
        if let stored = try? await db.allowedSenders(recipient: recipient) {
            cache.seedAllowed(recipient: recipient, senders: stored)
            return cache.allowState(recipient: recipient, sender: sender) == .quarantined
        }
        return false
    }

    // MARK: Operator bans

    public func ban(_ routingID: String, reason: String = "", at now: Date = Date(), until expiresAt: Date? = nil) async {
        try? await db.insertBan(routingID: routingID, reason: reason, now: now, expiresAt: expiresAt)
        cache.ban(routingID, expiresAt: expiresAt)
    }

    @discardableResult
    public func unban(_ routingID: String) async -> Bool {
        cache.unban(routingID)
        return (try? await db.deleteBan(routingID: routingID)) ?? false
    }

    public func isBanned(_ routingID: String, at now: Date = Date()) async -> Bool {
        if !cache.isLoaded {
            let stored = (try? await db.bans()) ?? []
            cache.seedBans(stored)
        }
        return cache.isBanned(routingID, now: now)
    }

    /// Active bans (permanent or not yet expired).
    public func banned(at now: Date = Date()) async -> [BanRecord] {
        let stored = (try? await db.bans()) ?? []
        return stored.filter { record in
            guard let expiry = record.expiresAt else { return true }
            return expiry > now
        }
    }

    /// Legacy alias for active bans.
    public func bans() async -> [BanRecord] { await banned() }

    /// Remove expired temporary bans; returns how many rows were deleted.
    @discardableResult
    public func purgeExpiredBans(at now: Date = Date()) async -> Int {
        let removed = (try? await db.purgeExpiredBans(now: now)) ?? 0
        if removed > 0 {
            cache.reloadBans((try? await db.bans()) ?? [])
        }
        return removed
    }

    // MARK: Shadow bans (accept-and-drop)

    public func shadowBan(_ routingID: String, reason: String = "", at now: Date = Date()) async {
        try? await db.insertShadowBan(routingID: routingID, reason: reason, now: now)
        cache.shadowBan(routingID)
    }

    @discardableResult
    public func shadowUnban(_ routingID: String) async -> Bool {
        cache.shadowUnban(routingID)
        return (try? await db.deleteShadowBan(routingID: routingID)) ?? false
    }

    public func isShadowBanned(_ routingID: String) async -> Bool {
        if !cache.shadowLoadedFlag {
            let stored = (try? await db.shadowBans()) ?? []
            cache.seedShadowBans(stored.map(\.routingID))
        }
        return cache.isShadowBanned(routingID)
    }

    public func shadowBanned() async -> [BanRecord] {
        (try? await db.shadowBans()) ?? []
    }
}

/// Lock-protected caches (the store is a value type).
final class BlockCache: @unchecked Sendable {
    enum AllowState: Equatable { case allowed, quarantined }

    private let lock = NSLock()
    private var blocked: [String: Set<String>] = [:]
    /// Presence of a key means the recipient synced an allowlist; an empty set
    /// is a valid synced empty list.
    private var allowed: [String: Set<String>] = [:]
    /// routingID -> expiry timeInterval (0 = permanent)
    private var bans: [String: Double] = [:]
    private var bansLoaded = false
    private var shadowBans: Set<String> = []
    private var shadowLoaded = false

    func isBlockedKnown(recipient: String, sender: String) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard let set = blocked[recipient] else { return nil }
        return set.contains(sender)
    }

    func isBlocked(recipient: String, sender: String) -> Bool {
        isBlockedKnown(recipient: recipient, sender: sender) ?? false
    }

    func blockedList(recipient: String) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        return blocked[recipient]?.sorted()
    }

    func seed(recipient: String, senders: [String]) {
        lock.lock(); defer { lock.unlock() }
        if blocked[recipient] == nil {
            blocked[recipient] = Set(senders)
        }
    }

    func block(recipient: String, senders: [String]) {
        lock.lock(); defer { lock.unlock() }
        blocked[recipient, default: []].formUnion(senders)
    }

    func unblock(recipient: String, senders: [String]) {
        lock.lock(); defer { lock.unlock() }
        blocked[recipient]?.subtract(senders)
    }

    // MARK: Allowlist

    func allowState(recipient: String, sender: String) -> AllowState? {
        lock.lock(); defer { lock.unlock() }
        guard let set = allowed[recipient] else { return nil }
        return set.contains(sender) ? .allowed : .quarantined
    }

    func allowedList(recipient: String) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        guard let set = allowed[recipient] else { return nil }
        return set.sorted()
    }

    func seedAllowed(recipient: String, senders: [String]) {
        lock.lock(); defer { lock.unlock() }
        if allowed[recipient] == nil {
            allowed[recipient] = Set(senders)
        }
    }

    func allow(recipient: String, senders: [String]) {
        lock.lock(); defer { lock.unlock() }
        allowed[recipient, default: []].formUnion(senders)
    }

    func unallow(recipient: String, senders: [String]) {
        lock.lock(); defer { lock.unlock() }
        allowed[recipient]?.subtract(senders)
    }

    // MARK: Bans

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return bansLoaded
    }

    func isBanned(_ routingID: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let expiry = bans[routingID] else { return false }
        return expiry == 0 || expiry > now.timeIntervalSince1970
    }

    func seedBans(_ records: [BanRecord]) {
        lock.lock(); defer { lock.unlock() }
        bans = Dictionary(uniqueKeysWithValues: records.map { ($0.routingID, $0.expiresAt?.timeIntervalSince1970 ?? 0) })
        bansLoaded = true
    }

    func reloadBans(_ records: [BanRecord]) {
        seedBans(records)
    }

    func ban(_ routingID: String, expiresAt: Date?) {
        lock.lock(); defer { lock.unlock() }
        bans[routingID] = expiresAt?.timeIntervalSince1970 ?? 0
        bansLoaded = true
    }

    func unban(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        bans.removeValue(forKey: routingID)
    }

    // MARK: Shadow bans

    var shadowLoadedNow: Bool {
        lock.lock(); defer { lock.unlock() }
        return shadowLoaded
    }

    func shadowBan(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        shadowBans.insert(routingID)
        shadowLoaded = true
    }

    func shadowUnban(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        shadowBans.remove(routingID)
        shadowLoaded = true
    }

    func isShadowBanned(_ routingID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return shadowBans.contains(routingID)
    }

    var shadowLoadedFlag: Bool {
        lock.lock(); defer { lock.unlock() }
        return shadowLoaded
    }

    func seedShadowBans(_ ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        shadowBans = Set(ids)
        shadowLoaded = true
    }
}


