import Foundation

/// In-memory token bucket keyed per calling IP (PLAN-v5 §5.5 hardening). One
/// instance per endpoint (/push, /register). Best-effort — buckets reset on
/// restart, same model as the relay's limiter.
actor RateLimiter {
    private struct Bucket {
        var tokens: Double
        var lastRefill: ContinuousClock.Instant
    }

    /// Maximum burst size (bucket capacity).
    let capacity: Int
    /// Refill rate in tokens per second.
    let refillPerSecond: Double

    private var buckets: [String: Bucket] = [:]

    init(capacity: Int, refillPerSecond: Double) {
        self.capacity = max(1, capacity)
        self.refillPerSecond = max(0, refillPerSecond)
    }

    /// Bucket sized for `perMinute` tokens per minute (burst = perMinute).
    init(perMinute: Int) {
        self.init(capacity: perMinute, refillPerSecond: Double(perMinute) / 60.0)
    }

    /// Consume one token for `key`. Returns false when the bucket is empty —
    /// the caller answers 429.
    func allow(_ key: String) -> Bool {
        allow(key, at: .now)
    }

    /// Time-injected variant (tests).
    func allow(_ key: String, at now: ContinuousClock.Instant) -> Bool {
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
}
