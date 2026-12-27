import Foundation

/// In-process relay metrics: a handful of counters, a rejection breakdown,
/// latency histograms and gauges, rendered as Prometheus text for `/metrics`
/// and as JSON for `/admin/stats` (PLAN-v5 §5.6). Hand-rolled behind one lock
/// rather than swift-metrics: the surface is small, and it keeps the relay's
/// dependency tree unchanged.
public final class RelayMetrics: Sendable {
    public enum Counter: String, CaseIterable, Sendable {
        case sessionsAccepted
        case sessionsAuthenticated
        case authFailures
        case sessionsEvictedUnauthenticated
        case messagesRouted
        case messagesDeliveredLive
        case messagesPushed
        case messagesBlocked
        case ephemeralForwarded
        case ephemeralDropped
        case envelopesFetched
        case envelopesAcked
        case blobUploads
        case blobDownloads
        case blobUploadsRejected
        case pushTokensRegistered
        case envelopesEvicted
        case envelopesExpired
        case messagesQuarantined
        case shadowDropped
        case reportsRecorded
        case reportsResolved
        case cardsPublished
        case cardsFetched
        case pushHookRequests
        case pushHookFailures
        case turnCredentialsMinted
        case identityRotations
        case allowlistUpdates
        case pushPrefsUpdates
        case httpRequests
        case httpAuthFailures
        case loadShedActivations
    }

    public enum Rejection: String, CaseIterable, Sendable {
        case rate
        case identityRate
        case badSignature
        case dailyLimit
        case badRecipient
        case quota
        case storageFull
        case tooLarge
        case badEnvelope
        case unsupportedType
        case auth
        case pow
        case banned
        case senderQuota
        case inboxBytes
        case requestQuota
        case draining
        case httpAuth
        case loadShed
    }

    public enum Histogram: String, CaseIterable, Sendable {
        case routeLatency
        case fetchLatency
        case inboxCommitLatency
        case queueAge
        case pushHookLatency
    }

    public enum Gauge: String, CaseIterable, Sendable {
        case sessionsConnected
        case inboxDepth
        case registrations
        case blobBytesStored
        case rateBuckets
        case blocks
        case reportsPending
        case freeBytes
    }

    /// Upper bounds (seconds) shared by every histogram.
    public static let buckets: [Double] = [0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10]

    private struct HistogramState {
        var counts: [Int] = Array(repeating: 0, count: RelayMetrics.buckets.count + 1)
        var sum: Double = 0
        var count: Int64 = 0
    }

    /// JSON-friendly view for `/admin/stats`.
    public struct Snapshot: Codable, Equatable, Sendable {
        public var counters: [String: Int64]
        public var rejections: [String: Int64]
        public var histogramCounts: [String: Int64]
        public var histogramMeansSeconds: [String: Double]
        public var gauges: [String: Double]
    }

    private let lock = NSLock()
    private var counters: [Counter: Int64] = [:]
    private var rejections: [Rejection: Int64] = [:]
    private var histograms: [Histogram: HistogramState] = [:]
    private var gauges: [Gauge: Double] = [:]

    public init() {}

    public func increment(_ counter: Counter, _ by: Int64 = 1) {
        lock.lock(); defer { lock.unlock() }
        counters[counter, default: 0] += by
    }

    public func reject(_ reason: Rejection, _ by: Int64 = 1) {
        lock.lock(); defer { lock.unlock() }
        rejections[reason, default: 0] += by
    }

    public func observe(_ histogram: Histogram, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        var state = histograms[histogram] ?? HistogramState()
        var bucket = RelayMetrics.buckets.firstIndex { seconds <= $0 } ?? RelayMetrics.buckets.count
        if seconds < 0 { bucket = 0 }
        state.counts[bucket] += 1
        state.sum += max(0, seconds)
        state.count += 1
        histograms[histogram] = state
    }

    public func setGauge(_ gauge: Gauge, _ value: Double) {
        lock.lock(); defer { lock.unlock() }
        gauges[gauge] = value
    }

    public func addGauge(_ gauge: Gauge, _ delta: Double) {
        lock.lock(); defer { lock.unlock() }
        gauges[gauge, default: 0] += delta
    }

    public func value(_ counter: Counter) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return counters[counter] ?? 0
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var counts: [String: Int64] = [:]
        var means: [String: Double] = [:]
        for (histogram, state) in histograms {
            counts[histogram.rawValue] = state.count
            means[histogram.rawValue] = state.count > 0 ? state.sum / Double(state.count) : 0
        }
        return Snapshot(
            counters: Dictionary(uniqueKeysWithValues: counters.map { ($0.key.rawValue, $0.value) }),
            rejections: Dictionary(uniqueKeysWithValues: rejections.map { ($0.key.rawValue, $0.value) }),
            histogramCounts: counts,
            histogramMeansSeconds: means,
            gauges: Dictionary(uniqueKeysWithValues: gauges.map { ($0.key.rawValue, $0.value) })
        )
    }

    /// Prometheus exposition text (version 0.0.4).
    public func render() -> String {
        lock.lock(); defer { lock.unlock() }
        var out = "# HELP meshage_relay_up Whether the relay process is serving.\n"
        out += "# TYPE meshage_relay_up gauge\nmeshage_relay_up 1\n"

        out += "# HELP meshage_relay_events_total Counted events since start.\n# TYPE meshage_relay_events_total counter\n"
        for counter in Counter.allCases {
            out += "meshage_relay_events_total{event=\"\(snake(counter.rawValue))\"} \(counters[counter] ?? 0)\n"
        }
        out += "# HELP meshage_relay_rejections_total Rejected frames and requests by reason.\n# TYPE meshage_relay_rejections_total counter\n"
        for reason in Rejection.allCases {
            out += "meshage_relay_rejections_total{reason=\"\(reason.rawValue)\"} \(rejections[reason] ?? 0)\n"
        }
        for histogram in Histogram.allCases {
            let state = histograms[histogram] ?? HistogramState()
            let name = "meshage_relay_\(snake(histogram.rawValue))_seconds"
            out += "# HELP \(name) \(histogram.rawValue) latency.\n# TYPE \(name) histogram\n"
            var cumulative = 0
            for (index, bound) in RelayMetrics.buckets.enumerated() {
                cumulative += state.counts[index]
                out += "\(name)_bucket{le=\"\(bound)\"} \(cumulative)\n"
            }
            cumulative += state.counts[RelayMetrics.buckets.count]
            out += "\(name)_bucket{le=\"+Inf\"} \(cumulative)\n"
            out += "\(name)_sum \(state.sum)\n\(name)_count \(state.count)\n"
        }
        for gauge in Gauge.allCases {
            let name = "meshage_relay_\(snake(gauge.rawValue))"
            out += "# TYPE \(name) gauge\n\(name) \(gauges[gauge] ?? 0)\n"
        }
        return out
    }

    private func snake(_ name: String) -> String {
        var out = ""
        for character in name {
            if character.isUppercase, !out.isEmpty { out += "_" }
            out += character.lowercased()
        }
        return out
    }
}
