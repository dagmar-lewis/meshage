import Foundation
import MeshCore

/// Abuse-control record (PLAN §7/§12): signed registration by identity key,
/// with a per-identity daily message counter kept alongside the bundle.
public struct RegistrationRecord: Codable, Sendable, Equatable {
    /// 64-char hex routing ID (SHA-256 over the signing key SPKI).
    public var routingID: String
    /// `IdentityPublicBundle.base64` — re-verifiable proof of the registered key.
    public var pub: String
    public var firstSeen: Date
    public var lastSeen: Date
    /// Routed messages counted today (UTC day bucket, reset on rollover).
    public var dailyMessageCount: Int
    /// UTC day ("yyyy-MM-dd") the counter belongs to.
    public var dailyMessageDay: String

    public init(routingID: String, pub: String, firstSeen: Date, lastSeen: Date, dailyMessageCount: Int, dailyMessageDay: String) {
        self.routingID = routingID
        self.pub = pub
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.dailyMessageCount = dailyMessageCount
        self.dailyMessageDay = dailyMessageDay
    }
}

public enum RegistrationError: Error, Equatable {
    case invalidRoutingID
}

/// Signed-registration store (PLAN §7 "signed registration by identity key"),
/// rows in the relay's SQLite database. Daily counters live in memory and are
/// flushed by `flushCounters`, so a hello costs one small upsert and a routed
/// message costs no write at all — the file-backed store put a JSON write on
/// every hello, and a reconnect storm serialized behind it.
public struct RegistrationStore: Sendable {
    private let db: RelayDatabase
    private let counters = CounterCache()

    public init(dataDir: URL) throws {
        self.init(database: try RelayDatabase(path: dataDir.appendingPathComponent(RelayDatabase.fileName).path, legacyDataDir: dataDir))
    }

    public init(database: RelayDatabase) {
        self.db = database
    }

    /// Register (or re-register) an identity. Registration is the signed
    /// proof-of-possession performed at `/register` or during the WebSocket
    /// hello handshake (PLAN §7 "signed registration by identity key").
    /// Counters survive re-registration; `lastSeen` is refreshed.
    @discardableResult
    public func register(_ bundle: IdentityPublicBundle, at now: Date = Date()) async throws -> String {
        let routingID = Fingerprint.routingID(for: bundle)
        guard !routingID.isEmpty else { throw RegistrationError.invalidRoutingID }
        try await db.upsertRegistration(routingID: routingID, pub: bundle.base64, now: now)
        // Counters survive re-registration; the in-memory copy re-syncs from
        // the row only when it is missing (first use, or after `forget`).
        return routingID
    }

    public func isRegistered(_ routingID: String) async -> Bool {
        await record(routingID) != nil
    }

    public func record(_ routingID: String) async -> RegistrationRecord? {
        guard var stored = try? await db.registration(routingID: routingID) else { return nil }
        // The in-memory counter is ahead of the row between flushes; report it.
        if let counter = counters.snapshot(routingID) {
            stored.dailyMessageDay = counter.day
            stored.dailyMessageCount = counter.count
        }
        return stored
    }

    public var registeredCount: Int {
        get async { (try? await db.registrationCount()) ?? 0 }
    }

    /// Count one routed message against the per-identity daily cap (PLAN §12).
    /// Returns `false` when the identity is over `dailyLimit` for today (or is
    /// not registered, so it cannot be accounted).
    public func recordMessage(_ routingID: String, dailyLimit: Int, at now: Date = Date()) async -> Bool {
        if counters.needsLoad(routingID) {
            guard let stored = await record(routingID) else { return false }
            counters.seed(routingID, day: stored.dailyMessageDay, count: stored.dailyMessageCount)
        }
        let today = RelayDatabase.dayString(now)
        let incremented = counters.increment(routingID, today: today, limit: dailyLimit)
        if incremented { counters.markDirty(routingID) }
        return incremented
    }

    /// Persist counters changed since the last flush (called by the TTL
    /// sweep). A crash can lose up to one sweep interval of counter progress —
    /// acceptable for an abuse-control bound.
    public func flushCounters(at now: Date = Date()) async {
        let pending = counters.takeDirty()
        for (routingID, counter) in pending {
            try? await db.updateRegistrationCounter(routingID: routingID, count: counter.count, day: counter.day, now: now)
        }
    }

    /// Remove a registration (admin). Its in-memory counter goes too.
    @discardableResult
    public func forget(_ routingID: String) async -> Bool {
        counters.invalidate(routingID)
        return (try? await db.deleteRegistration(routingID: routingID)) ?? false
    }
}

/// Lock-protected daily counters. The store is a value type shared by every
/// hub task, so this is the one piece of mutable state.
final class CounterCache: @unchecked Sendable {
    struct Counter {
        var day: String
        var count: Int
    }

    private let lock = NSLock()
    private var counters: [String: Counter] = [:]
    private var dirty: [(routingID: String, counter: Counter)] = []

    func needsLoad(_ routingID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return counters[routingID] == nil
    }

    func invalidate(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        counters[routingID] = nil
    }

    func seed(_ routingID: String, day: String, count: Int) {
        lock.lock(); defer { lock.unlock() }
        if counters[routingID] == nil {
            counters[routingID] = Counter(day: day, count: count)
        }
    }

    /// Returns true when the message is allowed and was counted.
    func increment(_ routingID: String, today: String, limit: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var counter = counters[routingID] else { return false }
        if counter.day != today {
            counter = Counter(day: today, count: 0)
        }
        guard counter.count < limit else {
            counters[routingID] = counter
            return false
        }
        counter.count += 1
        counters[routingID] = counter
        return true
    }

    /// The in-memory counter, when one is loaded.
    func snapshot(_ routingID: String) -> Counter? {
        lock.lock(); defer { lock.unlock() }
        return counters[routingID]
    }

    func markDirty(_ routingID: String) {
        lock.lock(); defer { lock.unlock() }
        guard let counter = counters[routingID] else { return }
        if let index = dirty.firstIndex(where: { $0.routingID == routingID }) {
            dirty[index] = (routingID, counter)
        } else {
            dirty.append((routingID, counter))
        }
    }

    func takeDirty() -> [(routingID: String, counter: Counter)] {
        lock.lock(); defer { lock.unlock() }
        let pending = dirty
        dirty.removeAll()
        return pending
    }
}
