import Foundation

/// One identity's registered device tokens (PLAN §8 token registry).
struct DeviceRegistration: Codable, Sendable, Equatable {
    /// APNs *alert* device tokens (hex strings) — the remote-notification
    /// pushes from PLAN §8.
    var tokens: [String]
    /// PushKit *VoIP* device tokens (M6 D5). A separate token namespace —
    /// PushKit hands out different tokens than regular APNs registration.
    /// Optional so pre-calls `tokens.json` files keep decoding.
    var voipTokens: [String]?
    /// Last time any token was (re)registered for this identity.
    var lastSeen: Date
}

/// Actor over `<dataDir>/tokens.json` mapping routingID → device tokens.
///
/// The file is a single JSON document (atomic temp-file + rename on write) —
/// small, inspectable, no ORM. Tokens are pruned when APNs reports them
/// unregistered (PLAN §8) and by the periodic stale sweep (PLAN-v5 §5.5).
actor TokenStore {
    private let file: URL
    private var registrations: [String: DeviceRegistration] = [:]
    private var loaded = false

    init(dataDir: URL) {
        file = dataDir.appendingPathComponent("tokens.json")
    }

    /// Upsert one (routingID, token) mapping under the given push kind.
    func upsert(routingID: String, token: String, kind: PushKind = .alert, at now: Date = Date()) throws {
        loadIfNeeded()
        var registration = registrations[routingID] ?? DeviceRegistration(tokens: [], voipTokens: nil, lastSeen: now)
        switch kind {
        case .alert:
            if !registration.tokens.contains(token) {
                registration.tokens.append(token)
            }
        case .voip:
            var voip = registration.voipTokens ?? []
            if !voip.contains(token) {
                voip.append(token)
            }
            registration.voipTokens = voip
        }
        registration.lastSeen = now
        registrations[routingID] = registration
        try persist()
    }

    /// All tokens for an identity and push kind (empty when unknown).
    func tokens(for routingID: String, kind: PushKind = .alert) -> [String] {
        loadIfNeeded()
        guard let registration = registrations[routingID] else { return [] }
        return kind == .voip ? (registration.voipTokens ?? []) : registration.tokens
    }

    /// Remove one token (e.g. APNs reported it unregistered).
    func remove(routingID: String, token: String, kind: PushKind = .alert) throws {
        loadIfNeeded()
        guard var registration = registrations[routingID] else { return }
        switch kind {
        case .alert:
            registration.tokens.removeAll { $0 == token }
        case .voip:
            registration.voipTokens?.removeAll { $0 == token }
        }
        let alertEmpty = registration.tokens.isEmpty
        let voipEmpty = (registration.voipTokens ?? []).isEmpty
        if alertEmpty && voipEmpty {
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

    /// Stale-token sweep (PLAN-v5 §5.5): remove every identity whose
    /// `lastSeen` is before `cutoff`. `lastSeen` is per-identity — the app
    /// re-registers all its tokens together, so identities are pruned whole.
    /// Returns the number of identities pruned.
    @discardableResult
    func pruneStale(olderThan cutoff: Date) throws -> Int {
        loadIfNeeded()
        let stale = registrations.filter { $0.value.lastSeen < cutoff }.map(\.key)
        guard !stale.isEmpty else { return 0 }
        for routingID in stale {
            registrations.removeValue(forKey: routingID)
        }
        try persist()
        return stale.count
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
