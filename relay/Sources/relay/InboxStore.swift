import MeshCore
import Foundation

/// One envelope waiting in an inbox: its on-disk filename plus the decoded
/// envelope (so fetch never re-reads the file).
struct QueuedEnvelope: Sendable, Equatable {
    let filename: String
    let envelope: Envelope
}

/// Per-inbox state, lazily loaded from disk on first touch (PLAN §7 storage).
struct InboxState: Sendable {
    var queue: [QueuedEnvelope] = []
    var lastTouch: Date
}

enum InboxError: Error, Equatable {
    case quotaExceeded(limit: Int)
}

/// Store-and-forward inboxes (PLAN §7): `<dataDir>/inboxes/<routingID>/<iso8601>-<uuid>.envelope`.
///
/// One actor holding all state — simplest correct shape for this load. Each
/// queued envelope is one raw `Envelope.encoded()` file; envelopes REMAIN
/// queued until the recipient acks them by envelope id. Envelope timestamps
/// (from the filename) drive TTL cleanup.
actor InboxStore {
    private let root: URL
    private var states: [String: InboxState] = [:]

    /// ISO8601 with fractional seconds so filenames sort chronologically.
    private static let filenameFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(dataDir: URL) {
        root = dataDir.appendingPathComponent("inboxes", isDirectory: true)
    }

    // MARK: Queue operations

    /// Queue an envelope for `routingID`. Throws `.quotaExceeded` when the
    /// inbox already holds `maxInbox` envelopes — the relay answers the
    /// sender with a "quota" relay error and drops (PLAN §7).
    ///
    /// Idempotent per (routingID, envelope id): a retry that races the first
    /// delivery queues nothing new and returns `false`, so at-least-once
    /// sender retries can never duplicate a stored envelope (PLAN-v5 §4.2).
    @discardableResult
    func enqueue(routingID: String, envelope: Envelope, maxInbox: Int, at now: Date = Date()) throws -> Bool {
        var state = try state(for: routingID, now: now)
        guard state.queue.count < maxInbox else {
            throw InboxError.quotaExceeded(limit: maxInbox)
        }
        if state.queue.contains(where: { $0.envelope.id == envelope.id }) {
            return false
        }
        let filename = "\(Self.filenameFormatter.string(from: now))-\(UUID().uuidString).envelope"
        let data = try envelope.encoded()
        try Self.ensureDir(inboxDir(routingID))
        try data.write(to: inboxDir(routingID).appendingPathComponent(filename), options: .atomic)
        state.queue.append(QueuedEnvelope(filename: filename, envelope: envelope))
        state.lastTouch = now
        states[routingID] = state
        return true
    }

    /// All queued envelopes for this identity, oldest first. They REMAIN
    /// queued until acked (PLAN §7 fetch-then-ack pull model).
    func fetchAll(routingID: String, at now: Date = Date()) -> [Envelope] {
        guard var state = try? state(for: routingID, now: now) else { return [] }
        state.lastTouch = now
        states[routingID] = state
        return state.queue.map(\.envelope)
    }

    /// Delete one queued envelope by envelope id. Returns whether it existed.
    func ack(routingID: String, envelopeID: String) -> Bool {
        ack(routingID: routingID, envelopeIDs: [envelopeID]) > 0
    }

    /// Delete queued envelopes by id (batched ack). Returns how many existed.
    func ack(routingID: String, envelopeIDs: [String]) -> Int {
        guard var state = try? state(for: routingID), !envelopeIDs.isEmpty else { return 0 }
        let ids = Set(envelopeIDs)
        var removedNames: [String] = []
        state.queue.removeAll { entry in
            if ids.contains(entry.envelope.id) {
                removedNames.append(entry.filename)
                return true
            }
            return false
        }
        guard !removedNames.isEmpty else { return 0 }
        for name in removedNames {
            try? FileManager.default.removeItem(at: inboxDir(routingID).appendingPathComponent(name))
        }
        states[routingID] = state
        return removedNames.count
    }

    func count(routingID: String) -> Int {
        (try? state(for: routingID))?.queue.count ?? 0
    }

    // MARK: TTL cleanup (PLAN §7)

    /// Delete every queued envelope enqueued before `cutoff`, across loaded
    /// and unloaded inboxes. Returns the number removed.
    func purge(before cutoff: Date) -> Int {
        var removed = 0
        for routingID in Array(states.keys) {
            guard var state = states[routingID] else { continue }
            let fresh = state.queue.filter { entry in
                guard let ts = Self.timestamp(fromFilename: entry.filename) else {
                    return true // conservative: unparseable names are never swept
                }
                return ts >= cutoff
            }
            let dropped = state.queue.count - fresh.count
            if dropped > 0 {
                let freshNames = Set(fresh.map(\.filename))
                for entry in state.queue where !freshNames.contains(entry.filename) {
                    try? FileManager.default.removeItem(at: inboxDir(routingID).appendingPathComponent(entry.filename))
                }
                state.queue = fresh
                states[routingID] = state
                removed += dropped
            }
        }
        // Inboxes never touched this process: sweep their directories directly.
        let fm = FileManager.default
        let dirNames = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        for dirName in dirNames where states[dirName] == nil {
            let dir = root.appendingPathComponent(dirName, isDirectory: true)
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in names where name.hasSuffix(".envelope") {
                if let ts = Self.timestamp(fromFilename: name), ts < cutoff {
                    try? fm.removeItem(at: dir.appendingPathComponent(name))
                    removed += 1
                }
            }
        }
        return removed
    }

    // MARK: Internals

    private func inboxDir(_ routingID: String) -> URL {
        root.appendingPathComponent(routingID, isDirectory: true)
    }

    /// Lazy disk load: sorted by filename (chronological), corrupt files are
    /// removed so one bad write can never wedge an inbox.
    private func state(for routingID: String, now: Date = Date()) throws -> InboxState {
        if let existing = states[routingID] { return existing }
        var queue: [QueuedEnvelope] = []
        let fm = FileManager.default
        let dir = inboxDir(routingID)
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".envelope") }
            .sorted()
        for name in names {
            guard let data = fm.contents(atPath: dir.appendingPathComponent(name).path),
                  let envelope = try? Envelope.decode(data) else {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
                continue
            }
            queue.append(QueuedEnvelope(filename: name, envelope: envelope))
        }
        let state = InboxState(queue: queue, lastTouch: now)
        states[routingID] = state
        return state
    }

    /// Filename shape: `<iso8601-with-fractional-seconds>-<UUID>.envelope`.
    static func timestamp(fromFilename filename: String) -> Date? {
        guard filename.hasSuffix(".envelope") else { return nil }
        let base = String(filename.dropLast(".envelope".count))
        // The UUID suffix is 36 chars plus the separating hyphen.
        guard base.count > 37 else { return nil }
        let iso = String(base.dropLast(37))
        return filenameFormatter.date(from: iso)
    }

    static func ensureDir(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}
