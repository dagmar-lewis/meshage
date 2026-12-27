import Foundation

/// Percentile summary of one latency series, in milliseconds (wire-format for
/// the JSON report).
struct SeriesSummary: Codable {
    let count: Int
    let meanMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let maxMs: Double

    static func empty() -> SeriesSummary {
        SeriesSummary(count: 0, meanMs: 0, p50Ms: 0, p95Ms: 0, p99Ms: 0, maxMs: 0)
    }
}

/// A collected latency series plus named counters — everything a scenario's
/// summary table and JSON report are built from. Touched from many client
/// tasks, so all access is lock-guarded.
final class RunStats: @unchecked Sendable {
    private let lock = NSLock()
    private var series: [String: [Double]] = [:] // seconds
    private var counters: [String: Int] = [:]

    /// Record one latency observation in seconds (rendered as ms in reports).
    func observe(_ name: String, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        series[name, default: []].append(seconds)
    }

    /// Add `n` to a counter (default 1).
    func add(_ name: String, _ n: Int = 1) {
        lock.lock(); defer { lock.unlock() }
        counters[name, default: 0] += n
    }

    func counter(_ name: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counters[name] ?? 0
    }

    func summary(_ name: String) -> SeriesSummary {
        lock.lock(); defer { lock.unlock() }
        return SeriesSummary(samples: series[name] ?? [])
    }

    func allSeriesNames() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return series.keys.sorted()
    }

    /// A stable, sorted view of every counter (for the report tables).
    func allCounters() -> [(name: String, value: Int)] {
        lock.lock(); defer { lock.unlock() }
        return counters.sorted { $0.key < $1.key }.map { (name: $0.key, value: $0.value) }
    }
}

extension SeriesSummary {
    init(samples: [Double]) {
        guard !samples.isEmpty else {
            self = SeriesSummary.empty()
            return
        }
        let sorted = samples.sorted()
        func percentile(_ q: Double) -> Double {
            let rank = min(max(Int((q * Double(sorted.count)).rounded(.up)), 1), sorted.count)
            return sorted[rank - 1] * 1_000 // seconds → ms
        }
        let mean = sorted.reduce(0, +) / Double(sorted.count) * 1_000
        self.init(
            count: sorted.count,
            meanMs: mean,
            p50Ms: percentile(0.50),
            p95Ms: percentile(0.95),
            p99Ms: percentile(0.99),
            maxMs: sorted.last! * 1_000
        )
    }
}

/// Milliseconds formatting for the summary tables.
func ms(_ value: Double) -> String {
    String(format: "%.1f", value)
}

/// Elapsed seconds between a `ContinuousClock` instant and now.
func elapsed(since start: ContinuousClock.Instant) -> Double {
    let components = (ContinuousClock.now - start).components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

/// Poll `condition` until it holds or the timeout passes. Returns true when
/// the condition held. (The relay's own tests poll the same way — the frames
/// arrive on event loops no client task is waiting on.)
func pollUntil(timeout: Duration, interval: Duration = .milliseconds(10), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: interval)
    }
    return await condition()
}

/// Run `body` for at most `seconds` (a grace window for in-flight work).
func settle(seconds: Double) async {
    guard seconds > 0 else { return }
    try? await Task.sleep(for: .nanoseconds(Int64(seconds * 1_000_000_000)))
}

/// Run `body` on at most `limit` clients at a time, starting a new one as
/// each finishes. `body` must not throw (callers count per-client failures
/// themselves).
func withBoundedConcurrency(_ count: Int, limit: Int, _ body: @escaping @Sendable (Int) async -> Void) async {
    guard count > 0, limit > 0 else { return }
    await withTaskGroup(of: Void.self) { group in
        var started = 0
        func fill(_ completed: Int) {
            while started < count, started - completed < limit {
                let index = started
                started += 1
                group.addTask { await body(index) }
            }
        }
        fill(0)
        var completed = 0
        for await _ in group {
            completed += 1
            fill(completed)
        }
    }
}

/// A tiny lock-guarded integer for counts collected across concurrent tasks.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment(_ n: Int = 1) {
        lock.lock(); defer { lock.unlock() }
        value += n
    }

    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Random bytes for a message body (opaque ciphertext-shaped load).
func randomBytes(count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: max(count, 0))
    for index in bytes.indices {
        bytes[index] = UInt8.random(in: .min ... .max)
    }
    return Data(bytes)
}
