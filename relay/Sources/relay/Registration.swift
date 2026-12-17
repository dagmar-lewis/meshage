import MeshCore
import Foundation

/// Abuse-control record (PLAN §7/§12): signed registration by identity key,
/// with per-identity daily message counters stored alongside the bundle.
struct RegistrationRecord: Codable, Sendable, Equatable {
    /// 64-char hex routing ID (SHA-256 over the signing key SPKI).
    var routingID: String
    /// `IdentityPublicBundle.base64` — re-verifiable proof of the registered key.
    var pub: String
    var firstSeen: Date
    var lastSeen: Date
    /// Routed messages counted today (UTC day bucket, reset on rollover).
    var dailyMessageCount: Int
    /// UTC day ("yyyy-MM-dd") the counter belongs to.
    var dailyMessageDay: String
}

enum RegistrationError: Error, Equatable {
    case invalidRoutingID
}

/// File-backed registration store: `<dataDir>/registered/<routingID>.json`,
/// one JSON file per identity — simple, inspectable, no ORM (PLAN §7 storage).
actor RegistrationStore {
    private let root: URL
    private var records: [String: RegistrationRecord] = [:]
    private var loaded = false
    /// Identities whose in-memory daily counter changed since the last flush.
    private var dirty: Set<String> = []

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    init(dataDir: URL) {
        root = dataDir.appendingPathComponent("registered", isDirectory: true)
    }

    /// Register (or re-register) an identity. Registration is the signed
    /// proof-of-possession performed at `/register` or during the WebSocket
    /// hello handshake (PLAN §7 "signed registration by identity key").
    /// Counters survive re-registration; `lastSeen` is refreshed.
    func register(_ bundle: IdentityPublicBundle, at now: Date = Date()) throws -> String {
        let routingID = Fingerprint.routingID(for: bundle)
        guard !routingID.isEmpty else { throw RegistrationError.invalidRoutingID }
        var record = currentRecord(routingID)
            ?? RegistrationRecord(
                routingID: routingID,
                pub: bundle.base64,
                firstSeen: now,
                lastSeen: now,
                dailyMessageCount: 0,
                dailyMessageDay: Self.dayString(now)
            )
        record.pub = bundle.base64
        record.lastSeen = now
        records[routingID] = record
        try persist(record)
        return routingID
    }

    func isRegistered(_ routingID: String) -> Bool {
        currentRecord(routingID) != nil
    }

    func record(_ routingID: String) -> RegistrationRecord? {
        currentRecord(routingID)
    }

    var registeredCount: Int {
        ensureLoaded()
        return records.count
    }

    /// Count one routed message against the per-identity daily cap (PLAN §12).
    /// Returns `false` when the identity is over `dailyLimit` for today (or is
    /// not registered, so it cannot be accounted).
    ///
    /// Counter writes stay in memory and are flushed by `flushCounters` —
    /// persisting a JSON file per routed message put a write on every send's
    /// hot path.
    func recordMessage(_ routingID: String, dailyLimit: Int, at now: Date = Date()) -> Bool {
        guard var record = currentRecord(routingID) else { return false }
        let day = Self.dayString(now)
        if record.dailyMessageDay != day {
            record.dailyMessageDay = day
            record.dailyMessageCount = 0
        }
        guard record.dailyMessageCount < dailyLimit else { return false }
        record.dailyMessageCount += 1
        records[routingID] = record
        dirty.insert(routingID)
        return true
    }

    /// Persist records whose daily counters changed since the last flush
    /// (called by the TTL sweep). A crash can lose up to one sweep interval of
    /// counter progress — acceptable for an abuse-control bound.
    func flushCounters() {
        let pending = dirty
        dirty.removeAll()
        for routingID in pending {
            if let record = records[routingID] {
                try? persist(record)
            }
        }
    }

    // MARK: Internals

    /// Lazy load from disk on first touch; disk records win over nothing,
    /// in-memory records win over disk (they are always fresher).
    private func currentRecord(_ routingID: String) -> RegistrationRecord? {
        ensureLoaded()
        return records[routingID]
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            guard let data = fm.contents(atPath: root.appendingPathComponent(name).path),
                  let record = try? JSONDecoder().decode(RegistrationRecord.self, from: data) else {
                continue
            }
            records[record.routingID] = record
        }
    }

    private func persist(_ record: RegistrationRecord) throws {
        try Self.ensureDir(root)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try data.write(to: root.appendingPathComponent("\(record.routingID).json"), options: .atomic)
    }

    private static func dayString(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    static func ensureDir(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}
