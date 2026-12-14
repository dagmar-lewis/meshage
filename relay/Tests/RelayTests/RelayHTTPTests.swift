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
        services = TestSupport.makeServices(dataDir: dataDir)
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

    private func blobAuthHeaders(_ keystore: SoftwareIdentityKeystore, method: String, id: String) throws -> HTTPHeaders {
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        let sig = try keystore.sign(Data("\(method):\(id)".utf8))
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
            headers: try blobAuthHeaders(keystore, method: "PUT", id: id),
            body: ByteBuffer(bytes: [UInt8](payload))
        )
        XCTAssertEqual(put.status, .created)

        let get = try await perform(.GET, "blob/\(id)")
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
            headers: try blobAuthHeaders(keystore, method: "GET", id: id),
            body: payload
        )
        XCTAssertEqual(wrongSig.status, .unauthorized)
    }

    func testBlobPutForbiddenForUnregisteredIdentity() async throws {
        // Valid signature, but the identity never registered.
        let keystore = SoftwareIdentityKeystore()
        let id = UUID().uuidString.lowercased()
        let res = try await perform(
            .PUT,
            "blob/\(id)",
            headers: try blobAuthHeaders(keystore, method: "PUT", id: id),
            body: ByteBuffer(bytes: [UInt8](Data("x".utf8)))
        )
        XCTAssertEqual(res.status, .forbidden)
    }

    func testBlobPutTooLarge() async throws {
        // Own app instance with a tightened RELAY_MAX_BLOB_BYTES, so the
        // shared app's routes are not registered twice.
        let keystore = SoftwareIdentityKeystore()
        let dir = TestSupport.tempDir()
        let tightServices = TestSupport.makeServices(dataDir: dir) { config in
            config.maxBlobBytes = 8
        }
        let tightApp = try await Application.make(.testing)
        try await RelayEntryPoint.configure(tightApp, services: tightServices)
        try await TestSupport.register(tightServices, keystore)
        do {
            let id = UUID().uuidString.lowercased()
            let tester = try tightApp.testable()
            let headers = try blobAuthHeaders(keystore, method: "PUT", id: id)
            let request = XCTHTTPRequest(
                method: .PUT,
                url: URI(string: "/blob/\(id)"),
                headers: headers,
                body: ByteBuffer(bytes: [UInt8](Data(repeating: 9, count: 10)))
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
                headers: try blobAuthHeaders(keystore, method: "PUT", id: bad),
                body: ByteBuffer(bytes: [UInt8](Data("x".utf8)))
            )
            XCTAssertEqual(res.status, .badRequest, "expected 400 for id '\(bad)'")
        }
    }

    func testBlobGetUnknown() async throws {
        let id = UUID().uuidString.lowercased()
        let res = try await perform(.GET, "blob/\(id)")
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
        let res = try await perform(.GET, "blob/\(id)")
        XCTAssertEqual(res.status, .notFound)
    }
}
