import Foundation

/// One identity's registered device tokens (PLAN §8 token registry).
struct DeviceRegistration: Codable, Sendable, Equatable {
    /// APNs device tokens (hex strings).
    var tokens: [String]
    /// Last time any token was (re)registered for this identity.
    var lastSeen: Date
}

/// Actor over `<dataDir>/tokens.json` mapping routingID → device tokens.
///
/// The file is a single JSON document (atomic temp-file + rename on write) —
/// small, inspectable, no ORM. Tokens are pruned when APNs reports them
/// unregistered (PLAN §8).
actor TokenStore {
    private let file: URL
    private var registrations: [String: DeviceRegistration] = [:]
    private var loaded = false

    init(dataDir: URL) {
        file = dataDir.appendingPathComponent("tokens.json")
    }

    /// Upsert one (routingID, token) mapping.
    func upsert(routingID: String, token: String, at now: Date = Date()) throws {
        loadIfNeeded()
        var registration = registrations[routingID] ?? DeviceRegistration(tokens: [], lastSeen: now)
        if !registration.tokens.contains(token) {
            registration.tokens.append(token)
        }
        registration.lastSeen = now
        registrations[routingID] = registration
        try persist()
    }

    /// All tokens for an identity (empty when unknown).
    func tokens(for routingID: String) -> [String] {
        loadIfNeeded()
        return registrations[routingID]?.tokens ?? []
    }

    /// Remove one token (e.g. APNs reported it unregistered).
    func remove(routingID: String, token: String) throws {
        loadIfNeeded()
        guard var registration = registrations[routingID] else { return }
        registration.tokens.removeAll { $0 == token }
        if registration.tokens.isEmpty {
            registrations.removeValue(forKey: routingID)
        } else {
            registrations[routingID] = registration
        }
        try persist()
    }

    /// Remove an identity entirely.
    func removeAll(routingID: String) throws {
        loadIfNeeded()
        guard registrations.removeValue(forKey: routingID) != nil else { return }
        try persist()
    }

    /// Every identity with at least one token (observability/tests).
    func registeredRoutingIDs() -> [String] {
        loadIfNeeded()
        return registrations.keys.sorted()
    }

    var registeredCount: Int {
        loadIfNeeded()
        return registrations.count
    }

    // MARK: Persistence

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: DeviceRegistration].self, from: data) else {
            return
        }
        registrations = decoded
    }

    private func persist() throws {
        try FS.ensureDir(file.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(registrations)
        // Atomic replace: temp file + rename.
        try data.write(to: file, options: .atomic)
    }
}

/// Filesystem helpers.
private enum FS {
    static func ensureDir(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}
