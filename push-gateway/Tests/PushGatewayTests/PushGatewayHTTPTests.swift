import MeshCore
import Foundation
import Vapor
import XCTVapor
import XCTest
@testable import PushGateway

/// HTTP integration over Vapor's in-memory test transport (PLAN §8 API):
/// register + push with a counting sender, shared-secret enforcement,
/// validation and the unregistered-token prune path.
final class PushGatewayHTTPTests: XCTestCase {
    private var app: Application!
    private var services: GatewayServices!
    private var sender: CountingPushSender!
    private var dataDir: URL!

    override func setUp() async throws {
        dataDir = TestSupport.tempDir()
        sender = CountingPushSender()
        services = TestSupport.makeServices(dataDir: dataDir, sender: sender)
        app = try await Application.make(.testing)
        try await PushGatewayEntryPoint.configure(app, services: services)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        try? FileManager.default.removeItem(at: dataDir)
    }

    // MARK: Test transport helpers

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
        let data = try JSONEncoder().encode(payload)
        return try await perform(method, path, headers: headers, body: ByteBuffer(bytes: [UInt8](data)))
    }

    // MARK: Health

    func testHealth() async throws {
        let res = try await perform(.GET, "health")
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(GatewayHealthResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertEqual(decoded.ok, true)
        XCTAssertEqual(decoded.version, 1)
    }

    // MARK: Register

    func testRegisterUpsertsToken() async throws {
        let routingID = String(repeating: "a", count: 64)
        let res = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "feedface0011", kind: nil))
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(RegisterAckResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertTrue(decoded.ok)
        let tokens = await services.tokens.tokens(for: routingID)
        XCTAssertEqual(tokens, ["feedface0011"])
    }

    func testRegisterRejectsBadRoutingID() async throws {
        let res = try await performJSON(.POST, "register", PushRegisterRequest(routingID: "not-hex", token: "feedface0011", kind: nil))
        XCTAssertEqual(res.status, .badRequest)
    }

    func testRegisterRejectsBadToken() async throws {
        let res = try await performJSON(.POST, "register", PushRegisterRequest(routingID: String(repeating: "a", count: 64), token: "zzzz-not-hex", kind: nil))
        XCTAssertEqual(res.status, .badRequest)
    }

    // MARK: Push

    func testPushSendsToAllRegisteredTokens() async throws {
        let routingID = String(repeating: "b", count: 64)
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "feedface0001", kind: nil))
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "feedface0002", kind: nil))

        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: "https://relay.example", kind: nil, preview: nil, conv: nil))
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(PushResultResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertEqual(decoded.sent, 2)
        let sends = await sender.recorded()
        XCTAssertEqual(sends.count, 2)
        XCTAssertTrue(sends.allSatisfy { $0.routingID == routingID })
    }

    func testPushUnknownRoutingIDSendsNothing() async throws {
        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: String(repeating: "c", count: 64), relayURL: nil, kind: nil, preview: nil, conv: nil))
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(PushResultResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertEqual(decoded.sent, 0)
        let sends = await sender.recorded()
        XCTAssertTrue(sends.isEmpty)
    }

    func testPushPrunesUnregisteredTokens() async throws {
        let routingID = String(repeating: "d", count: 64)
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "deadbeef01", kind: nil))
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "cafebabe02", kind: nil))
        await sender.failUnregistered("deadbeef01")

        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: nil, kind: nil, preview: nil, conv: nil))
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(PushResultResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertEqual(decoded.sent, 1)
        let tokens = await services.tokens.tokens(for: routingID)
        XCTAssertEqual(tokens, ["cafebabe02"])
    }

    func testPushRejectsBadRoutingID() async throws {
        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: "nope", relayURL: nil, kind: nil, preview: nil, conv: nil))
        XCTAssertEqual(res.status, .badRequest)
    }

    // MARK: Preview + conv pass-through (decision D2)

    func testPushCarriesPreviewAndConvToSender() async throws {
        let routingID = String(repeating: "f", count: 64)
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "feedface0003", kind: nil))

        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: nil, kind: nil, preview: "AAECAwQ=", conv: "conv-9"))
        XCTAssertEqual(res.status, .ok)
        let sends = await sender.recorded()
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?.preview, "AAECAwQ=")
        XCTAssertEqual(sends.first?.conv, "conv-9")
    }

    func testPushDropsOversizePreview() async throws {
        let routingID = String(repeating: "0", count: 64)
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "feedface0004", kind: nil))

        // One byte over the cap: the preview is dropped with a warning — the
        // alert degrades to the content-free fallback, the push still goes.
        let oversize = String(repeating: "A", count: 3001)
        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: nil, kind: nil, preview: oversize, conv: nil))
        XCTAssertEqual(res.status, .ok)
        var sends = await sender.recorded()
        XCTAssertEqual(sends.count, 1)
        XCTAssertNil(sends.first?.preview)

        // Exactly at the cap it passes through.
        let atCap = String(repeating: "B", count: 3000)
        _ = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: nil, kind: nil, preview: atCap, conv: nil))
        sends = await sender.recorded()
        XCTAssertEqual(sends.last?.preview, atCap)
    }

    func testVoipPushDropsPreviewAndKeepsConv() async throws {
        let routingID = String(repeating: "1", count: 64)
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "feedface0005", kind: "voip"))

        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: nil, kind: "voip", preview: "AAECAwQ=", conv: "conv-7"))
        XCTAssertEqual(res.status, .ok)
        let sends = await sender.recorded()
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?.kind, .voip)
        XCTAssertNil(sends.first?.preview)
        XCTAssertEqual(sends.first?.conv, "conv-7")
    }

    // MARK: Prune vs keep on APNs rejections

    func testPushPrunesInvalidTokensButKeepsRejectedOnes() async throws {
        let routingID = String(repeating: "2", count: 64)
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "deadbeef01", kind: nil))
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "cafebabe02", kind: nil))
        _ = try await performJSON(.POST, "register", PushRegisterRequest(routingID: routingID, token: "facefeed03", kind: nil))
        await sender.failUnregistered("deadbeef01") // 410 / 400 BadDeviceToken → prune
        await sender.failRejected("cafebabe02")     // other 400 → log, keep

        let res = try await performJSON(.POST, "push", PushHookRequest(routingID: routingID, relayURL: nil, kind: nil, preview: nil, conv: nil))
        XCTAssertEqual(res.status, .ok)
        let decoded = try JSONDecoder().decode(PushResultResponse.self, from: Data(res.body.readableBytesView))
        XCTAssertEqual(decoded.sent, 1)
        let tokens = await services.tokens.tokens(for: routingID)
        XCTAssertEqual(tokens, ["cafebabe02", "facefeed03"])
    }

    // MARK: Shared secret

    func testSharedSecretEnforced() async throws {
        // Separate app instance with a configured shared secret.
        let dir = TestSupport.tempDir()
        let counting = CountingPushSender()
        let secured = TestSupport.makeServices(dataDir: dir, mutate: { config in
            config.sharedSecret = "sekrit"
        }, sender: counting)
        let securedApp = try await Application.make(.testing)
        try await PushGatewayEntryPoint.configure(securedApp, services: secured)

        func call(_ path: String, secret: String?, routingID: String = String(repeating: "e", count: 64)) async throws -> TestingHTTPResponse {
            var headers = HTTPHeaders()
            if let secret {
                headers.add(name: "X-Shared-Secret", value: secret)
            }
            let data: Data
            if path == "push" {
                data = try JSONEncoder().encode(PushHookRequest(routingID: routingID, relayURL: nil, kind: nil, preview: nil, conv: nil))
            } else {
                data = try JSONEncoder().encode(PushRegisterRequest(routingID: routingID, token: "feedface0099", kind: nil))
            }
            headers.replaceOrAdd(name: .contentType, value: "application/json")
            let tester = try securedApp.testable()
            let request = XCTHTTPRequest(
                method: .POST,
                url: URI(string: "/" + path),
                headers: headers,
                body: ByteBuffer(bytes: [UInt8](data))
            )
            return try await tester.performTest(request: request)
        }

        // Missing and wrong secrets are rejected on both endpoints.
        let registerNoSecret = try await call("register", secret: nil)
        XCTAssertEqual(registerNoSecret.status, .unauthorized)
        let registerWrongSecret = try await call("register", secret: "wrong")
        XCTAssertEqual(registerWrongSecret.status, .unauthorized)
        let pushNoSecret = try await call("push", secret: nil)
        XCTAssertEqual(pushNoSecret.status, .unauthorized)

        // The right secret passes.
        let registerOK = try await call("register", secret: "sekrit")
        XCTAssertEqual(registerOK.status, .ok)
        let pushOK = try await call("push", secret: "sekrit")
        XCTAssertEqual(pushOK.status, .ok)

        try? await securedApp.asyncShutdown()
    }

    func testNoSharedSecretConfiguredMeansOpen() async throws {
        // The default services have no shared secret: headerless calls work.
        let res = try await performJSON(.POST, "register", PushRegisterRequest(routingID: String(repeating: "1", count: 64), token: "feedface0011", kind: nil))
        XCTAssertEqual(res.status, .ok)
    }

    // MARK: Rate limits (per-IP token buckets, PLAN-v5 §5.5)

    /// Own app with tiny per-minute limits (the shared "unknown" bucket of
    /// the test transport counts every call).
    private func makeLimitedApp(
        pushPerMin: Int,
        registerPerMin: Int
    ) async throws -> (Application, CountingPushSender, URL) {
        let dir = TestSupport.tempDir()
        let counting = CountingPushSender()
        let limited = TestSupport.makeServices(dataDir: dir, mutate: { config in
            config.pushRateLimitPerMin = pushPerMin
            config.registerRateLimitPerMin = registerPerMin
        }, sender: counting)
        let app = try await Application.make(.testing)
        try await PushGatewayEntryPoint.configure(app, services: limited)
        return (app, counting, dir)
    }

    func testPushRateLimitReturns429() async throws {
        let (app, _, dir) = try await makeLimitedApp(pushPerMin: 2, registerPerMin: 120)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tester = try app.testable()
        func push() async throws -> TestingHTTPResponse {
            let data = try JSONEncoder().encode(PushHookRequest(routingID: String(repeating: "3", count: 64), relayURL: nil, kind: nil, preview: nil, conv: nil))
            let request = XCTHTTPRequest(
                method: .POST,
                url: URI(string: "/push"),
                headers: HTTPHeaders([("content-type", "application/json")]),
                body: ByteBuffer(bytes: [UInt8](data))
            )
            return try await tester.performTest(request: request)
        }

        let first = try await push()
        let second = try await push()
        let third = try await push()
        XCTAssertEqual(first.status, .ok)
        XCTAssertEqual(second.status, .ok)
        XCTAssertEqual(third.status, .tooManyRequests)

        try? await app.asyncShutdown()
    }

    func testRegisterRateLimitReturns429() async throws {
        let (app, _, dir) = try await makeLimitedApp(pushPerMin: 600, registerPerMin: 1)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tester = try app.testable()
        func register(_ token: String) async throws -> TestingHTTPResponse {
            let data = try JSONEncoder().encode(PushRegisterRequest(routingID: String(repeating: "4", count: 64), token: token, kind: nil))
            let request = XCTHTTPRequest(
                method: .POST,
                url: URI(string: "/register"),
                headers: HTTPHeaders([("content-type", "application/json")]),
                body: ByteBuffer(bytes: [UInt8](data))
            )
            return try await tester.performTest(request: request)
        }

        let first = try await register("feedface0011")
        let second = try await register("feedface0012")
        XCTAssertEqual(first.status, .ok)
        XCTAssertEqual(second.status, .tooManyRequests)

        try? await app.asyncShutdown()
    }
}
