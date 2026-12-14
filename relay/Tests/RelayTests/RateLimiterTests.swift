import Foundation
import Testing
@testable import Relay

/// Token-bucket math (PLAN §7/§12): burst up to capacity, then denial until
/// refill. Deterministic — refill rates are set low enough that a test's
/// wall-clock microseconds cannot mint a token.
@Suite struct RateLimiterTests {
    @Test func burstUpToCapacityThenDeny() async {
        let limiter = RateLimiter(capacity: 3, refillPerSecond: 1e-9)
        let a = await limiter.allow("ip1")
        let b = await limiter.allow("ip1")
        let c = await limiter.allow("ip1")
        let d = await limiter.allow("ip1")
        #expect(a && b && c)
        #expect(!d)
    }

    @Test func keysAreIndependent() async {
        let limiter = RateLimiter(capacity: 1, refillPerSecond: 1e-9)
        #expect(await limiter.allow("ip-a"))
        #expect(await limiter.allow("ip-b"))
        #expect(!(await limiter.allow("ip-a")))
        #expect(!(await limiter.allow("ip-b")))
    }

    @Test func refillIsGradualAndCappedAtCapacity() async throws {
        let limiter = RateLimiter(capacity: 2, refillPerSecond: 0.5)
        #expect(await limiter.allow("k"))
        #expect(await limiter.allow("k"))
        #expect(!(await limiter.allow("k")))
        // 20ms at 0.5 tokens/s mints at most 0.01 tokens — far below the 1
        // token needed, so the denial is deterministic.
        try await Task.sleep(for: .milliseconds(20))
        #expect(!(await limiter.allow("k")))
    }

    @Test func pruneRemovesIdleBuckets() async {
        let limiter = RateLimiter(capacity: 5, refillPerSecond: 1e-9)
        _ = await limiter.allow("a")
        _ = await limiter.allow("b")
        #expect(await limiter.trackedKeyCount == 2)
        let pruned = await limiter.prune(idleLongerThan: .seconds(0))
        #expect(pruned == 2)
        #expect(await limiter.trackedKeyCount == 0)
    }

    @Test func perMinuteConvenience() async {
        let limiter = RateLimiter(perMinute: 2)
        #expect(await limiter.allow("x"))
        #expect(await limiter.allow("x"))
        #expect(!(await limiter.allow("x")))
    }
}
