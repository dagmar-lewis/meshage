import Foundation

/// In-memory token bucket (PLAN §7/§12 abuse controls). One instance per
/// purpose (register / blob / ws-messages), keyed per IP or per identity.
/// The per-identity daily cap lives in `RegistrationStore` (survives
/// restarts); these buckets are best-effort and reset on restart.
public actor RateLimiter {
    private struct Bucket {
        var tokens: Double
        var lastRefill: ContinuousClock.Instant
    }

    /// Maximum burst size (bucket capacity).
    public let capacity: Int
    /// Refill rate in tokens per second.
    public let refillPerSecond: Double

    private var buckets: [String: Bucket] = [:]

    public init(capacity: Int, refillPerSecond: Double) {
        self.capacity = max(1, capacity)
        self.refillPerSecond = max(0, refillPerSecond)
    }

    /// Bucket sized for `perMinute` tokens per minute (burst = perMinute).
    public init(perMinute: Int) {
        self.init(capacity: perMinute, refillPerSecond: Double(perMinute) / 60.0)
    }

    /// Consume one token for `key`. Returns false when the bucket is empty —
    /// the caller answers 429 (HTTP) or a "rate" relay error (WS).
    public func allow(_ key: String) -> Bool {
        let now = ContinuousClock.now
        var bucket = buckets[key] ?? Bucket(tokens: Double(capacity), lastRefill: now)
        let elapsed = now - bucket.lastRefill
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        bucket.tokens = min(Double(capacity), bucket.tokens + seconds * refillPerSecond)
        bucket.lastRefill = now
        guard bucket.tokens >= 1.0 else {
            buckets[key] = bucket
            return false
        }
        bucket.tokens -= 1.0
        buckets[key] = bucket
        return true
    }

    /// Drop buckets idle longer than `idle` (called by the TTL sweep).
    public func prune(idleLongerThan idle: Duration) -> Int {
        let now = ContinuousClock.now
        var removed = 0
        for (key, bucket) in buckets {
            let seconds = (now - bucket.lastRefill).secondsComponent
            if seconds >= Double(idle.components.seconds) {
                buckets.removeValue(forKey: key)
                removed += 1
            }
        }
        return removed
    }

    /// Number of tracked keys (observability/tests).
    public var trackedKeyCount: Int {
        buckets.count
    }
}

extension Duration {
    /// Seconds as a Double (components-based, no floating overflow).
    var secondsComponent: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
