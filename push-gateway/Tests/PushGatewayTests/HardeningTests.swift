import APNSCore
import Foundation
import Testing
@testable import PushGateway

/// Hardening (PLAN-v5 §5.5 / §5.9): constant-time shared-secret compare,
/// per-IP rate limiting, the APNs rejection → prune mapping, and the periodic
/// stale-token sweep.
@Suite struct HardeningTests {
    // MARK: Constant-time secret compare

    @Test func constantTimeCompareBasics() {
        #expect(constantTimeEquals("", ""))
        #expect(constantTimeEquals("sekrit", "sekrit"))
        // Differing content, differing length, and the missing-header case.
        #expect(!constantTimeEquals("sekrit", "wrong"))
        #expect(!constantTimeEquals("short", "shorter"))
        #expect(!constantTimeEquals("sekrit", ""))
    }

    @Test func constantTimeCompareAgreesWithBuiltinEquality() {
        // Deterministic pseudo-random pairs: the XOR-fold must agree with
        // Swift's == on equal and unequal pairs alike.
        var state: UInt64 = 0x1234_5678_9abc_def0
        func nextByte() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        func nextChar() -> Character {
            alphabet[Int(nextByte()) % alphabet.count]
        }
        for _ in 0..<200 {
            let length = 1 + Int(nextByte()) % 24
            let a = String((0..<length).map { _ in nextChar() })
            var b = a
            if nextByte() % 2 == 0 {
                var chars = Array(b)
                chars[Int(nextByte()) % length] = nextChar()
                b = String(chars)
            }
            #expect(constantTimeEquals(a, b) == (a == b))
        }
    }

    // MARK: Per-IP rate limiting

    @Test func rateLimiterBurstThenContinuousRefill() async {
        let limiter = RateLimiter(perMinute: 2)
        let t0 = ContinuousClock.now
        #expect(await limiter.allow("ip", at: t0))
        #expect(await limiter.allow("ip", at: t0))
        // Bucket empty: no more tokens at the same instant.
        #expect(await !limiter.allow("ip", at: t0))
        // 2 tokens/min = 1 token per 30 s, exactly one refilled by now.
        #expect(await limiter.allow("ip", at: t0.advanced(by: .seconds(30))))
        #expect(await !limiter.allow("ip", at: t0.advanced(by: .seconds(30))))
        // Refill never exceeds the burst capacity.
        #expect(await limiter.allow("ip", at: t0.advanced(by: .seconds(600))))
        #expect(await limiter.allow("ip", at: t0.advanced(by: .seconds(600))))
    }

    @Test func rateLimiterIsPerKey() async {
        let limiter = RateLimiter(perMinute: 1)
        let t0 = ContinuousClock.now
        #expect(await limiter.allow("10.0.0.1", at: t0))
        #expect(await !limiter.allow("10.0.0.1", at: t0))
        // A different IP has its own bucket.
        #expect(await limiter.allow("10.0.0.2", at: t0))
    }

    // MARK: APNs rejection mapping

    /// Build the error exactly the way APNSwift does: decode the reason out
    /// of the APNs error body.
    private func apnsError(status: Int, reason: String) throws -> APNSError {
        let body = try JSONDecoder().decode(
            APNSErrorResponse.self,
            from: Data("{\"reason\":\"\(reason)\"}".utf8)
        )
        return APNSError(responseStatus: status, apnsResponse: body)
    }

    @Test func deadTokensPruneOn410And400() throws {
        #expect(try PushDeliveryError.fromAPNsError(apnsError(status: 410, reason: "Unregistered")) == .unregistered)
        #expect(try PushDeliveryError.fromAPNsError(apnsError(status: 400, reason: "BadDeviceToken")) == .unregistered)
    }

    @Test func deviceTokenNotForTopicIsRejectedNotPruned() throws {
        // Token/topic mismatch is a config problem (wrong APNS_TOPIC or
        // sandbox/production split), not a dead token — log only.
        let mapped = try PushDeliveryError.fromAPNsError(apnsError(status: 400, reason: "DeviceTokenNotForTopic"))
        guard case .rejected = mapped else {
            Issue.record("expected .rejected, got \(mapped)")
            return
        }
    }

    @Test func unknownReasonIsRejectedNotPruned() throws {
        let mapped = try PushDeliveryError.fromAPNsError(apnsError(status: 400, reason: "PayloadTooLarge"))
        guard case .rejected = mapped else {
            Issue.record("expected .rejected, got \(mapped)")
            return
        }
    }

    // MARK: Stale-token sweep

    @Test func prunerSinglePassRemovesOnlyStaleRegistrations() async throws {
        let dir = TestSupport.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TokenStore(dataDir: dir)
        let now = Date()
        try await store.upsert(routingID: String(repeating: "a", count: 64), token: "fresh", at: now)
        try await store.upsert(routingID: String(repeating: "b", count: 64), token: "stale", at: now.addingTimeInterval(-61 * 86_400))

        let pruner = StaleTokenPruner(tokens: store, intervalSeconds: 86_400, ttlDays: 60, logger: .init(label: "pruner-tests"))
        let pruned = await pruner.pruneOnce(at: now)
        #expect(pruned == 1)
        #expect(await store.tokens(for: String(repeating: "b", count: 64)).isEmpty)
        #expect(await store.tokens(for: String(repeating: "a", count: 64)) == ["fresh"])
    }

    @Test func prunerSweepSurvivesRestart() async throws {
        // The sweep persists like every other store write
        // (stateSurvivesRestart semantics).
        let dir = TestSupport.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let first = StaleTokenPruner(
            tokens: TokenStore(dataDir: dir), intervalSeconds: 86_400, ttlDays: 60, logger: .init(label: "pruner-tests")
        )
        try await first.tokens.upsert(routingID: String(repeating: "c", count: 64), token: "stale", at: now.addingTimeInterval(-90 * 86_400))
        #expect(await first.pruneOnce(at: now) == 1)

        // A fresh store over the same dir sees the sweep's result.
        let second = TokenStore(dataDir: dir)
        #expect(await second.registeredCount == 0)
    }
}
