import MeshCore
import Foundation
import NIOCore
import Vapor
import XCTVapor
import XCTest
@testable import Relay

/// Real HTTP integration coverage over Vapor's in-memory test transport:
/// health, signed registration (valid/tampered/malformed), and the blob
/// endpoints (auth header, size cap, invalid ids, TTL 404). Stable on macOS.
final class RelayHTTPTests: XCTestCase {
    private var app: Application!
    private var services: RelayServices!
    private var dataDir: URL!

    override func setUp() async throws {
        dataDir = TestSupport.tempDir()
        services = try TestSupport.makeServices(dataDir: dataDir)
        app = try await Application.make(.testing)
        try await RelayEntryPoint.configure(app, services: services)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        try? FileManager.default.removeItem(at: dataDir)
    }

    // MARK: Test transport helpers

    /// One in-memory request → response (linear assertions, no closures).
    private func perform(
        _ method: HTTPMethod,
        _ path: String,
        headers: HTTPHeaders = [:],
        body: ByteBuffer = ByteBuffer()
    ) async throws -> TestingHTTPResponse {
        let tester = try app.testable()
        let request = XCTHTTPRequest(
            method: method,
            url: URI(string: "/" + path),
            headers: headers,
            body: body
        )
        return try await tester.performTest(request: request)
    }

    private func performJSON(
        _ method: HTTPMethod,
        _ path: String,
        _ payload: some Encodable,
        headers: HTTPHeaders = [:]
    ) async throws -> TestingHTTPResponse {
        var headers = headers
        headers.replaceOrAdd(name: .contentType, value: "application/json")
        let encoder = JSONEncoder()
        let data = try encoder.encode(payload)
        return try await perform(method, path, headers: headers, body: ByteBuffer(bytes: [UInt8](data)))
    }

    /// v2 blob upload headers: signature binds id + ciphertext SHA-256 +
    /// recipient + TTL + one-shot. `recipient` defaults to the uploader.
    private func blobPutHeaders(
        _ keystore: SoftwareIdentityKeystore,
        recipient: SoftwareIdentityKeystore? = nil,
        id: String,
        body: Data,
        ttl: Int? = nil,
        oneShot: Bool = false,
        shaOverride: String? = nil
    ) throws -> HTTPHeaders {
        let recipientID = Fingerprint.routingID(for: (recipient ?? keystore).publicBundle)
        let sha = shaOverride ?? Hashing.sha256Hex(body)
        let message = "PUT:\(id):\(sha):\(recipientID):\(ttl ?? 0):\(oneShot ? 1 : 0)"
        let sig = try keystore.sign(Data(message.utf8))
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        headers.add(name: "X-Chat-Recipient", value: (recipient ?? keystore).publicBundle.base64)
        headers.add(name: "X-Chat-Content-SHA256", value: sha)
        headers.add(name: "X-Chat-Sig", value: sig.base64EncodedString())
        if let ttl { headers.add(name: "X-Chat-TTL", value: String(ttl)) }
        if oneShot { headers.add(name: "X-Chat-One-Shot", value: "1") }
        return headers
    }

    private func blobAccessHeaders(
        _ keystore: SoftwareIdentityKeystore,
        action: String = "GET",
        id: String
    ) throws -> HTTPHeaders {
        let sig = try keystore.sign(Data("\(action):\(id)".utf8))
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        headers.add(name: "X-Chat-Sig", value: sig.base64EncodedString())
        return headers
    }

    // MARK: Health

    func testHealth() async throws {
        let res = try await perform(.GET, "health")
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(HealthResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertEqual(decoded.ok, true)
        XCTAssertEqual(decoded.version, 1)
    }

    // MARK: Registration

    func testRegisterWithValidSignature() async throws {
        let keystore = SoftwareIdentityKeystore()
        let sig = try keystore.sign(Data("register".utf8))
        let body = RegisterRequestBody(pub: keystore.publicBundle.base64, sig: sig.base64EncodedString())
        let res = try await performJSON(.POST, "register", body)
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(RegisterResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertTrue(decoded.ok)
        XCTAssertEqual(decoded.routingID, Fingerprint.routingID(for: keystore.publicBundle))
        let registered = await services.registrations.isRegistered(Fingerprint.routingID(for: keystore.publicBundle))
        XCTAssertTrue(registered)
    }

    func testRegisterRejectsTamperedSignature() async throws {
        let keystore = SoftwareIdentityKeystore()
        // Signature over the wrong bytes — must be rejected with 400.
        let sig = try keystore.sign(Data("not-register".utf8))
        let body = RegisterRequestBody(pub: keystore.publicBundle.base64, sig: sig.base64EncodedString())
        let res = try await performJSON(.POST, "register", body)
        XCTAssertEqual(res.status, .badRequest)
    }

    func testRegisterRejectsMalformedPayload() async throws {
        let res = try await performJSON(.POST, "register", ["pub": "!!!", "sig": "!!!"])
        XCTAssertEqual(res.status, .badRequest)
    }

    func testRegisterRejectsGarbageBody() async throws {
        let res = try await perform(.POST, "register", body: ByteBuffer(bytes: [UInt8](Data("nonsense".utf8))))
        XCTAssertEqual(res.status, .badRequest)
    }

    // MARK: Blobs

    func testBlobPutGetRoundTrip() async throws {
        let keystore = SoftwareIdentityKeystore()
        try await TestSupport.register(services, keystore)
        let id = UUID().uuidString.lowercased()
        let payload = Data("attachment-bytes-\(UUID().uuidString)".utf8)

        let put = try await perform(
            .PUT,
            "blob/\(id)",
            headers: try blobPutHeaders(keystore, recipient: keystore, id: id, body: payload),
            body: ByteBuffer(bytes: [UInt8](payload))
        )
        XCTAssertEqual(put.status, .created)

        let get = try await perform(.GET, "blob/\(id)", headers: try blobAccessHeaders(keystore, id: id))
        XCTAssertEqual(get.status, .ok)
        XCTAssertEqual(get.headers.first(name: .contentType), "application/octet-stream")
        XCTAssertEqual(Data(get.body.readableBytesView), payload)
    }

    func testBlobPutRequiresValidSignature() async throws {
        let keystore = SoftwareIdentityKeystore()
        try await TestSupport.register(services, keystore)
        let id = UUID().uuidString.lowercased()
        let payload = ByteBuffer(bytes: [UInt8](Data("x".utf8)))

        // Missing headers entirely.
        let missing = try await perform(.PUT, "blob/\(id)", body: payload)
        XCTAssertEqual(missing.status, .unauthorized)

        // Signature over the wrong method/id string.
        let wrongSig = try await perform(
            .PUT,
            "blob/\(id)",
            headers: try blobAccessHeaders(keystore, action: "GET", id: id),
            body: payload
        )
        XCTAssertEqual(wrongSig.status, .unauthorized)
    }

    func testBlobPutForbiddenForUnregisteredIdentity() async throws {
        // Valid signature, but the identity never registered.
        let keystore = SoftwareIdentityKeystore()
        let id = UUID().uuidString.lowercased()
        let payload = Data("x".utf8)
        let res = try await perform(
            .PUT,
            "blob/\(id)",
            headers: try blobPutHeaders(keystore, id: id, body: payload),
            body: ByteBuffer(bytes: [UInt8](payload))
        )
        XCTAssertEqual(res.status, .forbidden)
    }

    func testBlobPutTooLarge() async throws {
        // Own app instance with a tightened RELAY_MAX_BLOB_BYTES, so the
        // shared app's routes are not registered twice.
        let keystore = SoftwareIdentityKeystore()
        let dir = TestSupport.tempDir()
        let tightServices = try TestSupport.makeServices(dataDir: dir) { config in
            config.maxBlobBytes = 8
        }
        let tightApp = try await Application.make(.testing)
        try await RelayEntryPoint.configure(tightApp, services: tightServices)
        try await TestSupport.register(tightServices, keystore)
        do {
            let id = UUID().uuidString.lowercased()
            let tester = try tightApp.testable()
            let body = Data(repeating: 9, count: 10)
            let headers = try blobPutHeaders(keystore, id: id, body: body)
            let request = XCTHTTPRequest(
                method: .PUT,
                url: URI(string: "/blob/\(id)"),
                headers: headers,
                body: ByteBuffer(bytes: [UInt8](body))
            )
            let res = try await tester.performTest(request: request)
            XCTAssertEqual(res.status, .payloadTooLarge)
        }
        try? await tightApp.asyncShutdown()
    }

    func testBlobPutInvalidID() async throws {
        let keystore = SoftwareIdentityKeystore()
        try await TestSupport.register(services, keystore)
        // ".." is a real path segment that reaches the handler and must be
        // refused before any filesystem access; "not-a-uuid" likewise.
        for bad in ["..", "not-a-uuid"] {
            let res = try await perform(
                .PUT,
                "blob/\(bad)",
                headers: try blobPutHeaders(keystore, id: bad, body: Data("x".utf8)),
                body: ByteBuffer(bytes: [UInt8](Data("x".utf8)))
            )
            XCTAssertEqual(res.status, .badRequest, "expected 400 for id '\(bad)'")
        }
    }

    func testBlobGetUnknown() async throws {
        let id = UUID().uuidString.lowercased()
        let keystore = SoftwareIdentityKeystore()
        let res = try await perform(.GET, "blob/\(id)", headers: try blobAccessHeaders(keystore, id: id))
        XCTAssertEqual(res.status, .notFound)
    }

    func testBlobGetInvalidID() async throws {
        let res = try await perform(.GET, "blob/not-a-uuid")
        XCTAssertEqual(res.status, .badRequest)
    }

    func testBlobGetExpired() async throws {
        let id = UUID().uuidString.lowercased()
        // Upload directly with a backdated timestamp (beyond the 7-day TTL).
        try await services.blobs.put(
            id: id,
            data: Data("old".utf8),
            maxBytes: services.config.maxBlobBytes,
            at: Date().addingTimeInterval(-8 * 86_400)
        )
        let keystore = SoftwareIdentityKeystore()
        let res = try await perform(.GET, "blob/\(id)", headers: try blobAccessHeaders(keystore, id: id))
        XCTAssertEqual(res.status, .notFound)
    }

    // MARK: Readiness

    func testReady() async throws {
        let res = try await perform(.GET, "ready")
        XCTAssertEqual(res.status, .ok)
        let decoded = try adminDecoder.decode(ReadinessResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertTrue(decoded.ready)
        XCTAssertEqual(decoded.reasons, [])
    }

    func testReadyReportsANearlyFullVolume() async throws {
        let dir = TestSupport.tempDir()
        let tightServices = try TestSupport.makeServices(dataDir: dir) { config in
            config.minFreeBytes = 1 << 62
        }
        let tightApp = try await Application.make(.testing)
        try await RelayEntryPoint.configure(tightApp, services: tightServices)
        let res = try await perform(tightApp, .GET, "ready")
        XCTAssertEqual(res.status, .serviceUnavailable)
        let decoded = try adminDecoder.decode(ReadinessResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertFalse(decoded.ready)
        XCTAssertTrue(decoded.reasons.contains("data volume is nearly full"))
        try? await tightApp.asyncShutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Metrics and admin

    func testMetricsNeedTheAdminToken() async throws {
        // No token configured at all: the surface does not exist.
        let res = try await perform(.GET, "metrics")
        XCTAssertEqual(res.status, .unauthorized)

        let dir = TestSupport.tempDir()
        let tokenServices = try TestSupport.makeServices(dataDir: dir) { config in
            config.adminToken = "sekrit-token"
        }
        let tokenApp = try await Application.make(.testing)
        try await RelayEntryPoint.configure(tokenApp, services: tokenServices)

        let missing = try await perform(tokenApp, .GET, "metrics")
        XCTAssertEqual(missing.status, .unauthorized)
        let wrong = try await perform(tokenApp, .GET, "metrics", headers: ["X-Admin-Token": "sekrit-tokens"])
        XCTAssertEqual(wrong.status, .unauthorized)
        let ok = try await perform(tokenApp, .GET, "metrics", headers: ["X-Admin-Token": "sekrit-token"])
        XCTAssertEqual(ok.status, .ok)
        let text = String(decoding: ok.body.readableBytesView, as: UTF8.self)
        XCTAssertTrue(text.contains("meshage_relay_events_total"), "expected Prometheus text")
        try? await tokenApp.asyncShutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    func testAdminBanStatsUnbanForgetPrune() async throws {
        let dir = TestSupport.tempDir()
        let tokenServices = try TestSupport.makeServices(dataDir: dir) { config in
            config.adminToken = "sekrit-token"
        }
        let tokenApp = try await Application.make(.testing)
        try await RelayEntryPoint.configure(tokenApp, services: tokenServices)
        let auth: HTTPHeaders = ["X-Admin-Token": "sekrit-token"]

        let mallory = SoftwareIdentityKeystore()
        let malloryID = Fingerprint.routingID(for: mallory.publicBundle)
        try await TestSupport.register(tokenServices, mallory)

        // Guarded: no token → 401.
        let guarded = try await perform(tokenApp, .GET, "admin/stats")
        XCTAssertEqual(guarded.status, .unauthorized)

        // Ban, then the stats reflect it.
        let ban = try await performJSON(tokenApp, .POST, "admin/ban", ["routingID": malloryID, "reason": "spam"], headers: auth)
        XCTAssertEqual(ban.status, .ok)
        let banned = await tokenServices.blocklist.isBanned(malloryID)
        XCTAssertTrue(banned)

        let statsRes = try await perform(tokenApp, .GET, "admin/stats", headers: auth)
        XCTAssertEqual(statsRes.status, .ok)
        let stats = try adminDecoder.decode(AdminStats.self, from: Data(statsRes.body.readableBytesView))
        XCTAssertEqual(stats.registrations, 1)
        XCTAssertEqual(stats.bans.map(\.routingID), [malloryID])
        XCTAssertEqual(stats.bans.first?.reason, "spam")
        XCTAssertGreaterThanOrEqual(stats.uptimeSeconds, 0)

        // A banned identity is refused at HTTP registration too.
        let sig = try mallory.sign(Data("register".utf8))
        let register = try await performJSON(tokenApp, .POST, "register", RegisterRequestBody(pub: mallory.publicBundle.base64, sig: sig.base64EncodedString()))
        XCTAssertEqual(register.status, .forbidden)

        // Malformed id → 400. Unban → 200, then 404 the second time.
        let bad = try await performJSON(tokenApp, .POST, "admin/ban", ["routingID": "nope"], headers: auth)
        XCTAssertEqual(bad.status, .badRequest)
        let unban = try await performJSON(tokenApp, .POST, "admin/unban", ["routingID": malloryID], headers: auth)
        XCTAssertEqual(unban.status, .ok)
        let again = try await performJSON(tokenApp, .POST, "admin/unban", ["routingID": malloryID], headers: auth)
        XCTAssertEqual(again.status, .notFound)
        let bans = try await perform(tokenApp, .GET, "admin/bans", headers: auth)
        XCTAssertEqual(Data(bans.body.readableBytesView), Data("[]".utf8))

        // Forgetting a registration removes it (and 404s when absent).
        let forget = try await perform(tokenApp, .DELETE, "admin/registrations/\(malloryID)", headers: auth)
        XCTAssertEqual(forget.status, .noContent)
        let registered = await tokenServices.registrations.isRegistered(malloryID)
        XCTAssertFalse(registered)

        // Prune runs the sweep on demand.
        let prune = try await perform(tokenApp, .POST, "admin/prune", headers: auth)
        XCTAssertEqual(prune.status, .ok)
        try? await tokenApp.asyncShutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Blob quotas and the scoped body limit

    func testBlobQuotaPerIdentity() async throws {
        let keystore = SoftwareIdentityKeystore()
        let dir = TestSupport.tempDir()
        let tightServices = try TestSupport.makeServices(dataDir: dir) { config in
            config.maxBlobBytesPerIdentity = 100
        }
        let tightApp = try await Application.make(.testing)
        try await RelayEntryPoint.configure(tightApp, services: tightServices)
        try await TestSupport.register(tightServices, keystore)

        func put(_ bytes: Int) async throws -> TestingHTTPResponse {
            let id = UUID().uuidString.lowercased()
            let body = Data(repeating: 7, count: bytes)
            return try await perform(
                tightApp, .PUT, "blob/\(id)",
                headers: try blobPutHeaders(keystore, id: id, body: body),
                body: ByteBuffer(bytes: [UInt8](body))
            )
        }
        let first = try await put(60)
        XCTAssertEqual(first.status, .created)
        let second = try await put(60)
        XCTAssertEqual(second.status, .insufficientStorage)
        // Up to the quota is fine.
        let third = try await put(40)
        XCTAssertEqual(third.status, .created)
        try? await tightApp.asyncShutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    func testLargeBlobUploadStreamsPastTheCollectedBodyCap() async throws {
        // Regression: the route used to be registered with the default
        // collected body, so Vapor rejected anything over 16 KiB with 413
        // before the streaming handler ran — RELAY_MAX_BLOB_BYTES (25 MiB)
        // was unreachable. 64 KiB is four times the default cap.
        let keystore = SoftwareIdentityKeystore()
        try await TestSupport.register(services, keystore)
        let id = UUID().uuidString.lowercased()
        let payload = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let put = try await perform(
            .PUT, "blob/\(id)",
            headers: try blobPutHeaders(keystore, id: id, body: payload),
            body: ByteBuffer(bytes: payload)
        )
        XCTAssertEqual(put.status, .created, "\(put.body.string)")
        let get = try await perform(.GET, "blob/\(id)", headers: try blobAccessHeaders(keystore, id: id))
        XCTAssertEqual(get.status, .ok)
        XCTAssertEqual(Data(get.body.readableBytesView), payload)
    }

    func testBlobOverTheConfiguredMaximumIsRejected() async throws {
        let keystore = SoftwareIdentityKeystore()
        try await TestSupport.register(services, keystore)
        let id = UUID().uuidString.lowercased()
        let payload = Data(repeating: 1, count: services.config.maxBlobBytes + 1)
        let put = try await perform(
            .PUT, "blob/\(id)",
            headers: try blobPutHeaders(keystore, id: id, body: payload),
            body: ByteBuffer(bytes: payload)
        )
        XCTAssertEqual(put.status, .payloadTooLarge)
    }

    func testSmallRoutesKeepTheSmallBodyLimit() async throws {
        // Before the blob route streamed, the global cap was raised to the
        // blob limit, so any caller could make the relay buffer 25 MiB per
        // request on ANY route. It is back at Vapor's default; PUT /blob
        // enforces RELAY_MAX_BLOB_BYTES itself while streaming (above).
        XCTAssertEqual(app.routes.defaultMaxBodySize.value, 16 * 1024)
    }

    // MARK: Helpers for additional app instances

    private func perform(
        _ app: Application,
        _ method: HTTPMethod,
        _ path: String,
        headers: HTTPHeaders = [:],
        body: ByteBuffer = ByteBuffer()
    ) async throws -> TestingHTTPResponse {
        let tester = try app.testable()
        let request = XCTHTTPRequest(method: method, url: URI(string: "/" + path), headers: headers, body: body)
        return try await tester.performTest(request: request)
    }

    private func performJSON(
        _ app: Application,
        _ method: HTTPMethod,
        _ path: String,
        _ payload: some Encodable,
        headers: HTTPHeaders = [:]
    ) async throws -> TestingHTTPResponse {
        var headers = headers
        headers.replaceOrAdd(name: .contentType, value: "application/json")
        let data = try JSONEncoder().encode(payload)
        return try await perform(app, method, path, headers: headers, body: ByteBuffer(bytes: [UInt8](data)))
    }

    /// Admin JSON is written with ISO-8601 dates.
    private var adminDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
