import Foundation
import AsyncHTTPClient
import MeshCore
import NIOCore
import NIOHTTP1

/// The slice of `GET /admin/stats` the generator reports (see `AdminStats` in
/// Routes.swift — JSONDecoder ignores the fields it does not declare).
struct AdminStatsSummary: Codable {
    struct InboxDepth: Codable {
        let routingID: String
        let count: Int
    }

    let uptimeSeconds: Int
    let sessions: Int
    let connectedIdentities: Int
    let registrations: Int
    let inboxBytes: Int64
    let blobBytes: Int64
    let inboxDepth: [InboxDepth]?

    var totalInboxDepth: Int {
        (inboxDepth ?? []).reduce(0) { $0 + $1.count }
    }

    var tableRows: [(String, String)] {
        [
            ("uptime_s", "\(uptimeSeconds)"),
            ("sessions", "\(sessions)"),
            ("connected_identities", "\(connectedIdentities)"),
            ("registrations", "\(registrations)"),
            ("inbox_depth", "\(totalInboxDepth)"),
            ("inbox_bytes", "\(inboxBytes)"),
            ("blob_bytes", "\(blobBytes)"),
        ]
    }
}

/// HTTP surface used by the generator: `/health`, `/admin/stats`, the signed
/// `POST /register` endpoint, and the signed blob `PUT`/`GET` (S5).
final class AdminClient: @unchecked Sendable {
    private let client: HTTPClient
    private let baseURL: String
    private let adminToken: String?

    init(baseURL: String, adminToken: String?, eventLoopGroup: any EventLoopGroup) {
        self.client = HTTPClient(eventLoopGroupProvider: .shared(eventLoopGroup))
        self.baseURL = baseURL
        self.adminToken = adminToken
    }

    func shutdown() async throws {
        try? await client.shutdown()
    }

    // MARK: Raw requests

    private func request(
        _ method: HTTPMethod,
        _ path: String,
        headers: [(String, String)] = [],
        body: ByteBuffer? = nil,
        maxResponseBytes: Int = 4 * 1_048_576
    ) async throws -> (status: Int, body: Data) {
        var httpRequest = HTTPClientRequest(url: baseURL + path)
        httpRequest.method = method
        for (name, value) in headers {
            httpRequest.headers.add(name: name, value: value)
        }
        if let body {
            httpRequest.body = .bytes(body)
        }
        let response = try await client.execute(httpRequest, timeout: .seconds(120))
        let data = Data(buffer: try await response.body.collect(upTo: maxResponseBytes))
        return (Int(response.status.code), data)
    }

    // MARK: Health + admin

    /// True once `/health` answers 200.
    func waitUntilHealthy(timeout: Duration = .seconds(30)) async -> Bool {
        await pollUntil(timeout: timeout, interval: .milliseconds(250)) { [weak self] in
            guard let self else { return true }
            return (try? await self.request(.GET, "/health"))?.status == 200
        }
    }

    /// `GET /admin/stats` (nil when no token is configured or the call fails).
    func fetchStats() async -> AdminStatsSummary? {
        guard let adminToken else { return nil }
        guard let (status, data) = try? await request(.GET, "/admin/stats", headers: [("X-Admin-Token", adminToken)]),
              status == 200 else { return nil }
        return try? JSONDecoder().decode(AdminStatsSummary.self, from: data)
    }

    // MARK: Signed registration (PLAN §7: signed registration by identity key)

    /// `POST /register` with the signature over the fixed string "register".
    /// A signed hello also registers, but the blob scenario never opens a
    /// socket, so it takes the HTTP path.
    func register(_ keystore: SoftwareIdentityKeystore) async throws {
        let signature = try keystore.sign(Data("register".utf8))
        let payload = #"{"pub":"\#(keystore.publicBundle.base64)","sig":"\#(signature.base64EncodedString())"}"#
        // Vapor's `content.decode` needs the JSON content type.
        let (status, data) = try await request(.POST, "/register", headers: [
            ("Content-Type", "application/json"),
        ], body: ByteBuffer(string: payload))
        guard status == 200 else {
            throw AdminError.registrationFailed(status: status, body: String(decoding: data, as: UTF8.self))
        }
    }

    // MARK: Blobs (S5)

    /// `PUT /blob/:id` authenticated by `X-Chat-Sender`/`X-Chat-Sig`, the
    /// signature covering the fixed string `PUT:<id>` (Routes.swift). Returns
    /// the HTTP status.
    func putBlob(id: String, bytes: Data, keystore: SoftwareIdentityKeystore) async throws -> Int {
        let signature = try keystore.sign(Data("PUT:\(id)".utf8))
        let (status, _) = try await request(.PUT, "/blob/\(id)", headers: [
            ("X-Chat-Sender", keystore.publicBundle.base64),
            ("X-Chat-Sig", signature.base64EncodedString()),
        ], body: ByteBuffer(bytes: bytes))
        return status
    }

    /// `GET /blob/:id` — returns (status, downloaded bytes).
    func getBlob(id: String, maxBytes: Int) async throws -> (status: Int, body: Data) {
        try await request(.GET, "/blob/\(id)", maxResponseBytes: maxBytes + 1_048_576)
    }
}

enum AdminError: Error, CustomStringConvertible {
    case registrationFailed(status: Int, body: String)

    var description: String {
        switch self {
        case let .registrationFailed(status, body):
            return "POST /register failed with HTTP \(status): \(body)"
        }
    }
}

/// Poll `/admin/stats` until `sessions` reaches `target`, bounded by `timeout`.
/// Returns the elapsed seconds, or nil when it never got there (or no token).
func pollSessionsDrained(admin: AdminClient?, target: Int, timeout: Duration) async -> Double? {
    guard let admin else { return nil }
    let start = ContinuousClock.now
    let drained = await pollUntil(timeout: timeout, interval: .milliseconds(250)) { [weak admin] in
        guard let stats = await admin?.fetchStats() else { return false }
        return stats.sessions <= target
    }
    return drained ? elapsed(since: start) : nil
}
