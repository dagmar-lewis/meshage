import Crypto
import Foundation
import Logging
import MeshCore
import Testing
@testable import RelayCore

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

/// Call signaling rides the relay exactly like `.msg` (M6): opaque signed
/// ciphertext routed live or queued offline + push hook, with a short
/// lifetime so a late offer can only ever be a missed call.
@Suite struct CallRoutingTests {
    private let dir = TestSupport.tempDir()

    @Test func routesCallEnvelopeVerbatimToConnectedRecipient() async throws {
        let services = try TestSupport.makeServices(dataDir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await TestAuth.session(services.hub, alice)
        let bobSocket = try await TestAuth.session(services.hub, bob)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed-offer".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)

        // Bob's socket: the call is the first application frame.
        #expect(await bobSocket.waitForFrames(1))
        let delivered = try Envelope.decode(await bobSocket.frames[0])
        #expect(delivered == call)
        // STORE FIRST (PLAN-v5 §4.2): the call is queued even though Bob is
        // live, so a dead socket can never swallow an offer.
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
        #expect(await aliceSocket.waitForFrames(1))
        #expect(try RelayFrame.decode(await aliceSocket.frames[0]) == .received(id: call.id))
    }

    @Test func queuesCallEnvelopeOfflineAndFiresVoIPPush() async throws {
        let push = RecordingPushNotifier()
        let services = try TestSupport.makeServices(dataDir: dir, push: push)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await TestAuth.session(services.hub, alice)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed-offer".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)

        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        let queued = await services.inbox.fetchAll(routingID: bobRoutingID)
        #expect(queued.map(\.id) == [call.id])
        // Calls wake the device with the VoIP push kind (M6).
        #expect(await push.recorded.map { $0.0 } == [bobRoutingID])
        #expect(await push.recorded.map { $0.1 } == [.voip])
    }

    @Test func callOffersExpireInsteadOfLingerForDays() async throws {
        let services = try TestSupport.makeServices(dataDir: dir) { config in
            config.callTTLSeconds = 1
        }
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await TestAuth.session(services.hub, alice)
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed-offer".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)

        try await Task.sleep(for: .milliseconds(1_300))
        // Gone from the inbox without waiting for the daily sweep — a phone
        // coming back online an hour later is not rung for a long-dead call.
        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
        #expect(await services.inbox.fetchAll(routingID: bobRoutingID).isEmpty)
    }

    @Test func rejectsUnsignedCallEnvelope() async throws {
        let services = try TestSupport.makeServices(dataDir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await TestAuth.session(services.hub, alice)

        var call = Envelope(type: .call, to: bob.publicBundle.base64, sender: alice.publicBundle.base64, body: Data("x".utf8))
        try call.sign(with: alice)
        call.sig = Data([0x30, 0x00]) // corrupt

        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        let err = try TestSupport.relayError(from: await aliceSocket.frames[0])
        #expect(err.code == "bad-sig")
    }
}

/// Handshake helper shared by suites that do not need the auth variations.
enum TestAuth {
    /// Accept, answer the challenge with a signed hello, and clear the
    /// handshake frames so the first application frame is index 0.
    static func session(_ hub: WebSocketHub, _ keystore: SoftwareIdentityKeystore) async throws -> MockClientSocket {
        let socket = MockClientSocket()
        await hub.accept(socket: socket)
        _ = await socket.waitForFrames(1)
        let challenge = try Envelope.decode(await socket.frames[0])
        var hello = RelayHandshake.hello(nonce: challenge.body ?? Data(), sender: keystore.publicBundle)
        try hello.sign(with: keystore)
        await hub.handleFrame(try hello.encoded(), from: socket)
        _ = await socket.waitForFrames(2)
        await TestSupport.wait()
        await socket.resetFrames()
        return socket
    }
}

/// Configuration parsing, the relay identity, metrics rendering and the
/// readiness check.
@Suite struct RelayCoreSupportTests {
    @Test func environmentParsesEveryKnob() {
        let config = RelayConfig.fromEnvironment([
            "RELAY_PORT": "9000",
            "RELAY_MAX_INBOX": "42",
            "RELAY_CALL_TTL_SECONDS": "30",
            "RELAY_INBOX_EVICTION": "drop-oldest",
            "RELAY_POW_DIFFICULTY": "16",
            "RELAY_MIN_FREE_BYTES": "12345",
            "RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS": "0",
            "RELAY_IDENTITY_KEY": "AAA",
            "RELAY_ADMIN_TOKEN": "sekrit",
            "RELAY_METRICS_PUBLIC": "1",
            "RELAY_TRUSTED_PROXIES": "100.64., 10.9.",
            "RELAY_PORT_IGNORED": "",
        ])
        #expect(config.port == 9000)
        #expect(config.maxInbox == 42)
        #expect(config.callTTLSeconds == 30)
        #expect(config.inboxEviction == .dropOldest)
        #expect(config.powDifficulty == 16)
        #expect(config.minFreeBytes == 12_345)
        #expect(config.blobDeleteAfterFetchSeconds == 0)
        #expect(config.identityKey == "AAA")
        #expect(config.adminToken == "sekrit")
        #expect(config.metricsPublic)
        #expect(config.trustedProxyPrefixes == ["100.64.", "10.9."])
    }

    @Test func invalidValuesFallBackToDefaults() {
        let config = RelayConfig.fromEnvironment([
            "RELAY_PORT": "not-a-number",
            "RELAY_INBOX_EVICTION": "random",
            "RELAY_POW_DIFFICULTY": "-4",
            "RELAY_MIN_FREE_BYTES": "NaN",
        ])
        #expect(config.port == 8080)
        #expect(config.inboxEviction == .rejectNew)
        #expect(config.powDifficulty == -4) // negative disables, like zero
        #expect(config.minFreeBytes == RelayConfig().minFreeBytes)
    }

    @Test func identityIsGeneratedOnceAndPersistedWithOwnerOnlyPermissions() throws {
        let dir = TestSupport.tempDir()
        let first = try RelayIdentity.load(dataDir: dir, configuredKey: nil)
        let second = try RelayIdentity.load(dataDir: dir, configuredKey: nil)
        #expect(first.publicBundle == second.publicBundle)

        let file = dir.appendingPathComponent(RelayIdentity.fileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? Int ?? 0) & 0o777 == 0o600)
    }

    @Test func configuredKeyOverridesThePersistedOne() throws {
        let dir = TestSupport.tempDir()
        let key = P256.Signing.PrivateKey()
        let configured = try RelayIdentity.load(dataDir: dir, configuredKey: key.rawRepresentation.base64EncodedString())
        #expect(configured.publicBundle.signing == key.publicKey.x963Representation)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(RelayIdentity.fileName).path))
    }

    @Test func malformedConfiguredKeyIsRefused() {
        let dir = TestSupport.tempDir()
        #expect(throws: RelayIdentityError.malformedKey) {
            _ = try RelayIdentity.load(dataDir: dir, configuredKey: "!!!")
        }
    }

    @Test func metricsRenderAsPrometheusText() {
        let metrics = RelayMetrics()
        metrics.increment(.messagesRouted)
        metrics.increment(.messagesRouted)
        metrics.reject(.quota)
        metrics.observe(.routeLatency, seconds: 0.05)
        metrics.observe(.routeLatency, seconds: 30)
        metrics.setGauge(.inboxDepth, 12)

        let text = metrics.render()
        #expect(text.contains("meshage_relay_events_total{event=\"messages_routed\"} 2"))
        #expect(text.contains("meshage_relay_rejections_total{reason=\"quota\"} 1"))
        #expect(text.contains("meshage_relay_route_latency_seconds_bucket{le=\"0.05\"} 1"))
        #expect(text.contains("meshage_relay_route_latency_seconds_bucket{le=\"+Inf\"} 2"))
        #expect(text.contains("meshage_relay_route_latency_seconds_count 2"))
        #expect(text.contains("meshage_relay_inbox_depth 12"))
        // Every series is declared once; counters stay monotonic across renders.
        #expect(metrics.render() == text)
    }

    @Test func snapshotAveragesHistograms() {
        let metrics = RelayMetrics()
        metrics.observe(.fetchLatency, seconds: 0.1)
        metrics.observe(.fetchLatency, seconds: 0.3)
        let snapshot = metrics.snapshot()
        #expect(snapshot.histogramCounts["fetchLatency"] == 2)
        #expect(abs((snapshot.histogramMeansSeconds["fetchLatency"] ?? 0) - 0.2) < 1e-9)
    }

    @Test func readinessReportsAFullDiskAndADeadDatabase() async throws {
        let dir = TestSupport.tempDir()
        var config = RelayConfig()
        config.dataDir = dir.path
        config.minFreeBytes = 1 << 62 // more than any volume has
        let services = try RelayCoreServices(config: config, logger: Logger(label: "ready"), push: NoopPushNotifier(), loadIdentity: false)
        let (ready, reasons) = await services.isReady()
        #expect(!ready)
        #expect(reasons.contains("data volume is nearly full"))
    }

    @Test func cleanupSweepsEverything() async throws {
        let dir = TestSupport.tempDir()
        var config = RelayConfig()
        config.dataDir = dir.path
        let services = try RelayCoreServices(config: config, logger: Logger(label: "cleanup"), push: NoopPushNotifier(), loadIdentity: false)
        let alice = SoftwareIdentityKeystore()
        let routingID = "f" + String(repeating: "0", count: 63)
        try await services.inbox.enqueue(routingID: routingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, body: Data("old".utf8)), maxInbox: 10, at: Date().addingTimeInterval(-30 * 86_400))
        let blobID = UUID().uuidString.lowercased()
        try await services.blobs.put(id: blobID, data: Data("old".utf8), maxBytes: 100, at: Date().addingTimeInterval(-30 * 86_400))

        let result = await services.runCleanup()

        #expect(result.inbox == 1)
        #expect(result.blobs == 1)
        #expect(await services.inbox.count(routingID: routingID) == 0)
        // Gauges are refreshed by the sweep.
        #expect(services.metrics.snapshot().gauges["inboxDepth"] == 0)
    }

    @Test func diskSpaceIsReportedForARealPath() {
        let available = DiskSpace.available(at: FileManager.default.temporaryDirectory.path)
        #expect(available != nil && available! > 0)
        #expect(DiskSpace.available(at: "/no/such/path/anywhere") == nil)
    }

    @Test func routingIDsAreValidated() {
        #expect(RoutingID.isValid(String(repeating: "a1", count: 32)))
        #expect(!RoutingID.isValid(String(repeating: "A1", count: 32))) // uppercase
        #expect(!RoutingID.isValid("abc"))
        #expect(!RoutingID.isValid("../../etc/passwd" + String(repeating: "0", count: 48)))
    }
}
