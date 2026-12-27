import MeshCore
import RelayCore
import Foundation
import NIOCore
import Vapor
import XCTVapor
import XCTest
@testable import Relay

/// HTTP coverage for the relay expansion: signed card hosting, admin roles +
/// audit, temp/shadow bans/reports/settings/drain/rotation, v2 blob auth,
/// resumable uploads and the signed HTTP fallback API.
final class RelayFeatureHTTPTests: XCTestCase {
    private var app: Application!
    private var services: RelayServices!
    private var dataDir: URL!

    override func setUp() async throws {
        dataDir = TestSupport.tempDir()
        services = try TestSupport.makeServices(dataDir: dataDir) { config in
            config.adminToken = "write-token"
            config.adminReadToken = "read-token"
        }
        app = try await Application.make(.testing)
        try await RelayEntryPoint.configure(app, services: services)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        try? FileManager.default.removeItem(at: dataDir)
    }

    // MARK: helpers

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

    private func perform(
        _ method: HTTPMethod, _ path: String, headers: HTTPHeaders = [:], body: ByteBuffer = ByteBuffer()
    ) async throws -> TestingHTTPResponse {
        try await perform(app, method, path, headers: headers, body: body)
    }

    private func performJSON(
        _ method: HTTPMethod, _ path: String, _ object: [String: Any], headers: HTTPHeaders = [:]
    ) async throws -> TestingHTTPResponse {
        var headers = headers
        headers.replaceOrAdd(name: .contentType, value: "application/json")
        let data = try JSONSerialization.data(withJSONObject: object)
        return try await perform(method, path, headers: headers, body: ByteBuffer(bytes: [UInt8](data)))
    }

    private func isoDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func putCardHeaders(_ keystore: SoftwareIdentityKeystore, cardData: Data, routingID: String) throws -> HTTPHeaders {
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        let sig = try keystore.sign(Data("PUT-CARD:\(routingID):\(Hashing.sha256Hex(cardData))".utf8))
        headers.add(name: "X-Chat-Sig", value: sig.base64EncodedString())
        return headers
    }

    private func uploadHeaders(
        _ keystore: SoftwareIdentityKeystore, recipient: SoftwareIdentityKeystore? = nil,
        id: String, body: Data, ttl: Int? = nil, oneShot: Bool = false,
        offset: Int? = nil, total: Int? = nil, complete: Bool? = nil
    ) throws -> HTTPHeaders {
        let recipient = recipient ?? keystore
        let recipientID = Fingerprint.routingID(for: recipient.publicBundle)
        let sha = Hashing.sha256Hex(body)
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        headers.add(name: "X-Chat-Recipient", value: recipient.publicBundle.base64)
        headers.add(name: "X-Chat-Content-SHA256", value: sha)
        let message: String
        if let offset, let total, let complete {
            message = "PUTR:\(id):\(sha):\(recipientID):\(ttl ?? 0):\(oneShot ? 1 : 0):\(offset):\(total):\(complete ? 1 : 0)"
            headers.add(name: "X-Chat-Offset", value: String(offset))
            headers.add(name: "X-Chat-Upload-Total", value: String(total))
            headers.add(name: "X-Chat-Upload-Complete", value: complete ? "1" : "0")
        } else {
            message = "PUT:\(id):\(sha):\(recipientID):\(ttl ?? 0):\(oneShot ? 1 : 0)"
        }
        let sig = try keystore.sign(Data(message.utf8))
        headers.add(name: "X-Chat-Sig", value: sig.base64EncodedString())
        if let ttl { headers.add(name: "X-Chat-TTL", value: String(ttl)) }
        if oneShot { headers.add(name: "X-Chat-One-Shot", value: "1") }
        return headers
    }

    private func accessHeaders(_ keystore: SoftwareIdentityKeystore, action: String, id: String) throws -> HTTPHeaders {
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        let sig = try keystore.sign(Data("\(action):\(id)".utf8))
        headers.add(name: "X-Chat-Sig", value: sig.base64EncodedString())
        return headers
    }

    private func apiHeaders(
        _ keystore: SoftwareIdentityKeystore, method: String, path: String,
        body: Data = Data(), timestamp: Int64? = nil, nonce: String = UUID().uuidString
    ) throws -> HTTPHeaders {
        let ts = timestamp ?? Int64(Date().timeIntervalSince1970 * 1000)
        let canonical = "HTTP:\(method):\(path):\(ts):\(nonce):\(Hashing.sha256Hex(body))"
        let sig = try keystore.sign(Data(canonical.utf8))
        var headers = HTTPHeaders()
        headers.add(name: "X-Chat-Sender", value: keystore.publicBundle.base64)
        headers.add(name: "X-Chat-Sig", value: sig.base64EncodedString())
        headers.add(name: "X-Chat-Timestamp", value: String(ts))
        headers.add(name: "X-Chat-Nonce", value: nonce)
        return headers
    }

    // MARK: Cards

    func testCardHostingPublishesAndFetchesSignedCard() async throws {
        let keystore = SoftwareIdentityKeystore()
        let routingID = Fingerprint.routingID(for: keystore.publicBundle)
        try await TestSupport.register(services, keystore)
        let card = ContactCard(pub: keystore.publicBundle.base64, alias: "Alice", relay: "https://relay.example.com")
        let cardData = try JSONEncoder().encode(card)
        let put = try await perform(
            .PUT, "card/\(routingID)",
            headers: try putCardHeaders(keystore, cardData: cardData, routingID: routingID),
            body: ByteBuffer(bytes: [UInt8](cardData))
        )
        XCTAssertEqual(put.status, .ok, "\(put.body.string)")
        let published = try isoDecoder().decode(CardPublishResponse.self, from: Data(put.body.readableBytesView))
        XCTAssertEqual(published.routingID, routingID)
        XCTAssertTrue(published.url.hasSuffix("/c/\(routingID)"))

        // Short link /c/:id serves the exact card JSON.
        let get = try await perform(.GET, "c/\(routingID)")
        XCTAssertEqual(get.status, .ok)
        XCTAssertEqual(Data(get.body.readableBytesView), cardData)
        let aliasGet = try await perform(.GET, "card/\(routingID)")
        XCTAssertEqual(aliasGet.status, .ok)
        // CardCodec can parse the hosted URL payload.
        let parsed = try JSONDecoder().decode(ContactCard.self, from: Data(aliasGet.body.readableBytesView))
        XCTAssertEqual(parsed, card)

        // Wrong signer / mismatched routing ID refused.
        let mallory = SoftwareIdentityKeystore()
        let bad = try await perform(
            .PUT, "card/\(routingID)",
            headers: try putCardHeaders(mallory, cardData: cardData, routingID: routingID),
            body: ByteBuffer(bytes: [UInt8](cardData))
        )
        XCTAssertEqual(bad.status, .unauthorized)
        let unknown = try await perform(.GET, "c/\(String(repeating: "a", count: 64))")
        XCTAssertEqual(unknown.status, .notFound)
    }

    // MARK: Admin roles, audit, bans/reports/settings/drain/rotation

    func testAdminRolesAndAuditTrail() async throws {
        let read: HTTPHeaders = ["X-Admin-Token": "read-token"]
        let write: HTTPHeaders = ["X-Admin-Token": "write-token"]
        let victim = SoftwareIdentityKeystore()
        let victimID = Fingerprint.routingID(for: victim.publicBundle)
        try await TestSupport.register(services, victim)

        let stats = try await perform(.GET, "admin/stats", headers: read)
        XCTAssertEqual(stats.status, .ok)
        let config = try await perform(.GET, "admin/config", headers: read)
        XCTAssertEqual(config.status, .ok)
        XCTAssertTrue(config.body.string.contains("\"adminReadTokenConfigured\":true"))
        XCTAssertFalse(config.body.string.contains("write-token"))

        // Read token cannot mutate.
        let denied = try await performJSON(.POST, "admin/ban", ["routingID": victimID], headers: read)
        XCTAssertEqual(denied.status, .unauthorized)
        // Write token can.
        let banned = try await performJSON(.POST, "admin/ban", ["routingID": victimID, "reason": "abuse", "durationSeconds": 60], headers: write)
        XCTAssertEqual(banned.status, .ok, "\(banned.body.string)")
        let banResult = try isoDecoder().decode(AdminBanResult.self, from: Data(banned.body.readableBytesView))
        XCTAssertNotNil(banResult.expiresAt)
        // Read token can see the ban/audit.
        let bans = try await perform(.GET, "admin/bans", headers: read)
        XCTAssertTrue(bans.body.string.contains(victimID))
        let audit = try await perform(.GET, "admin/audit", headers: read)
        XCTAssertEqual(audit.status, .ok)
        XCTAssertTrue(audit.body.string.contains("\"action\":\"ban\""))
        // Unban works with write token.
        let unban = try await performJSON(.POST, "admin/unban", ["routingID": victimID], headers: write)
        XCTAssertEqual(unban.status, .ok)

        // Shadow ban endpoints.
        let shadow = try await performJSON(.POST, "admin/shadow-ban", ["routingID": victimID, "reason": "spam"], headers: write)
        XCTAssertEqual(shadow.status, .ok)
        let shadowList = try await perform(.GET, "admin/shadow-bans", headers: read)
        XCTAssertTrue(shadowList.body.string.contains(victimID))
        // Shadow-banned sender still gets relayReceived but nothing is stored (unit-tested at hub level too).
        let unshadow = try await performJSON(.POST, "admin/shadow-unban", ["routingID": victimID], headers: write)
        XCTAssertEqual(unshadow.status, .ok)
    }

    func testAdminReportsInboxSessionsAndSettings() async throws {
        let read: HTTPHeaders = ["X-Admin-Token": "read-token"]
        let write: HTTPHeaders = ["X-Admin-Token": "write-token"]
        let alice = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)
        let malloryID = Fingerprint.routingID(for: mallory.publicBundle)
        let report = try await services.reports.record(reporter: aliceID, accused: malloryID, messageIDs: ["m1"], reason: "spam")
        let env = try TestSupport.signedEnvelope(from: alice, type: .msg, to: mallory.publicBundle, body: Data("hi".utf8))
        try await services.inbox.enqueue(routingID: malloryID, envelope: env, maxInbox: 10)

        let reports = try await perform(.GET, "admin/reports", headers: read)
        XCTAssertEqual(reports.status, .ok)
        XCTAssertTrue(reports.body.string.contains(report.id))
        let resolve = try await performJSON(.POST, "admin/reports/\(report.id)/resolve", ["status": "resolved"], headers: write)
        XCTAssertEqual(resolve.status, .ok)

        let inbox = try await perform(.GET, "admin/inbox/\(malloryID)", headers: read)
        XCTAssertEqual(inbox.status, .ok)
        let summary = try JSONDecoder().decode(InboxAdminSummary.self, from: Data(inbox.body.readableBytesView))
        XCTAssertEqual(summary.count, 1)
        XCTAssertEqual(summary.bySender.first?.sender, aliceID)

        let sessions = try await perform(.GET, "admin/sessions", headers: read)
        XCTAssertEqual(sessions.status, .ok)

        let settings0 = try await perform(.GET, "admin/settings", headers: read)
        XCTAssertEqual(settings0.status, .ok)
        let changed = try await performJSON(.POST, "admin/settings", ["powDifficulty": 12, "inboxEviction": "drop-oldest"], headers: write)
        XCTAssertEqual(changed.status, .ok, "\(changed.body.string)")
        XCTAssertTrue(changed.body.string.contains("\"powDifficulty\":12"))
        XCTAssertTrue(changed.body.string.contains("\"inboxEviction\":\"drop-oldest\""))
        // Bad value refused.
        let bad = try await performJSON(.POST, "admin/settings", ["powDifficulty": 99], headers: write)
        XCTAssertEqual(bad.status, .badRequest)
    }

    func testDrainResumeAndIdentityRotation() async throws {
        let read: HTTPHeaders = ["X-Admin-Token": "read-token"]
        let write: HTTPHeaders = ["X-Admin-Token": "write-token"]
        let drain = try await performJSON(.POST, "admin/drain", [:], headers: write)
        XCTAssertEqual(drain.status, .ok)
        let ready = try await perform(.GET, "ready")
        XCTAssertEqual(ready.status, .serviceUnavailable)
        XCTAssertTrue(ready.body.string.contains("relay is draining"))
        let resume = try await performJSON(.POST, "admin/resume", [:], headers: write)
        XCTAssertEqual(resume.status, .ok)
        let readyAgain = try await perform(.GET, "ready")
        XCTAssertEqual(readyAgain.status, .ok)

        let before = try RelayIdentity.loadMaterial(dataDir: dataDir, configuredKey: nil)
        let rotate = try await performJSON(.POST, "admin/rotate-identity", [:], headers: write)
        XCTAssertEqual(rotate.status, .ok, "\(rotate.body.string)")
        let result = try JSONDecoder().decode(AdminRotateResult.self, from: Data(rotate.body.readableBytesView))
        XCTAssertEqual(result.chainLength, 1)
        XCTAssertNotEqual(result.sender, before.keystore.publicBundle.base64)
        XCTAssertTrue(result.routingID.count == 64)
        let after = try RelayIdentity.loadMaterial(dataDir: dataDir, configuredKey: nil)
        XCTAssertEqual(after.keystore.publicBundle.base64, result.sender)
        XCTAssertTrue(RelayRotation.verify(
            links: after.rotationChain,
            pinned: before.keystore.publicBundle,
            current: after.keystore.publicBundle
        ))
        let stats = try await perform(.GET, "admin/stats", headers: read)
        XCTAssertEqual(stats.status, .ok)
    }

    // MARK: Blobs v2 auth + resumable

    func testBlobAuthOwnershipContentHashAck() async throws {
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        try await TestSupport.register(services, alice)
        try await TestSupport.register(services, bob)
        let id = UUID().uuidString.lowercased()
        let payload = Data("ciphertext-\(UUID().uuidString)".utf8)

        let put = try await perform(
            .PUT, "blob/\(id)",
            headers: try uploadHeaders(alice, recipient: bob, id: id, body: payload, ttl: 3600),
            body: ByteBuffer(bytes: [UInt8](payload))
        )
        XCTAssertEqual(put.status, .created, "\(put.body.string)")

        // Unsigned GET refused; a non-recipient's signed GET refused.
        let unsignedGet = try await perform(.GET, "blob/\(id)")
        XCTAssertEqual(unsignedGet.status, .unauthorized)
        let wrong = try await perform(.GET, "blob/\(id)", headers: try accessHeaders(mallory, action: "GET", id: id))
        XCTAssertEqual(wrong.status, .forbidden)

        // Recipient GET receives the exact bytes.
        let get = try await perform(.GET, "blob/\(id)", headers: try accessHeaders(bob, action: "GET", id: id))
        XCTAssertEqual(get.status, .ok)
        XCTAssertEqual(Data(get.body.readableBytesView), payload)

        // Captured headers cannot overwrite with different content (hash mismatch).
        let tampered = Data("other-bytes".utf8)
        let overwrite = try await perform(
            .PUT, "blob/\(id)",
            headers: try uploadHeaders(alice, recipient: bob, id: id, body: payload, ttl: 3600),
            body: ByteBuffer(bytes: [UInt8](tampered))
        )
        XCTAssertEqual(overwrite.status, .badRequest)

        // Recipient ack deletes the blob; second ack 404s.
        let ack = try await perform(.POST, "blob/\(id)/ack", headers: try accessHeaders(bob, action: "ACK", id: id))
        XCTAssertEqual(ack.status, .noContent)
        let again = try await perform(.POST, "blob/\(id)/ack", headers: try accessHeaders(bob, action: "ACK", id: id))
        XCTAssertEqual(again.status, .notFound)
    }

    func testResumableBlobUploadOffsetsAndFinalize() async throws {
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        try await TestSupport.register(services, alice)
        let id = UUID().uuidString.lowercased()
        let whole = Data((0..<1200).map { UInt8($0 % 251) })
        let part1 = whole.subdata(in: 0..<500)
        let part2 = whole.subdata(in: 500..<1200)

        func send(_ chunk: Data, offset: Int, complete: Bool) async throws -> TestingHTTPResponse {
            try await perform(
                .PUT, "blob/\(id)",
                headers: try uploadHeaders(alice, recipient: bob, id: id, body: whole, offset: offset, total: whole.count, complete: complete),
                body: ByteBuffer(bytes: [UInt8](chunk))
            )
        }
        let first = try await send(part1, offset: 0, complete: false)
        XCTAssertEqual(first.status, .accepted, "\(first.body.string)")
        XCTAssertEqual(first.headers.first(name: "X-Chat-Upload-Offset"), "500")

        // Status endpoint reports the staged offset.
        let status = try await perform(.GET, "blob/\(id)/upload", headers: try accessHeaders(alice, action: "UPLOAD-STATUS", id: id))
        XCTAssertEqual(status.status, .ok)
        XCTAssertTrue(status.body.string.contains("\"offset\":500"))

        // Wrong offset is rejected without mutating the staged file.
        let wrong = try await send(Data("x".utf8), offset: 400, complete: false)
        XCTAssertEqual(wrong.status, .conflict)

        // Premature complete is rejected, staged data stays resumable.
        let early = try await send(Data("y".utf8), offset: 500, complete: true)
        XCTAssertEqual(early.status, .badRequest)

        // Final chunk commits the blob.
        let second = try await send(part2, offset: 500, complete: true)
        XCTAssertEqual(second.status, .created, "\(second.body.string)")
        let get = try await perform(.GET, "blob/\(id)", headers: try accessHeaders(bob, action: "GET", id: id))
        XCTAssertEqual(get.status, .ok)
        XCTAssertEqual(Data(get.body.readableBytesView), whole)
    }

    // MARK: Signed HTTP fallback API

    func testHTTPFallbackSendFetchAckStatus() async throws {
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        var envelope = Envelope(type: .msg, to: bob.publicBundle.base64, conv: "conv-http", ts: 1_700_000_000_000, sender: alice.publicBundle.base64, body: Data("sealed".utf8))
        try envelope.sign(with: alice)
        let envelopeData = try envelope.encoded()

        let sendHeaders = try apiHeaders(alice, method: "POST", path: "/api/send", body: envelopeData)
        let send = try await perform(.POST, "api/send", headers: sendHeaders, body: ByteBuffer(bytes: [UInt8](envelopeData)))
        XCTAssertEqual(send.status, .ok, "\(send.body.string)")
        let sent = try JSONDecoder().decode(APISendResponse.self, from: Data(send.body.readableBytesView))
        XCTAssertEqual(sent.id, envelope.id)
        XCTAssertTrue(sent.queued)
        let queuedCount = await services.inbox.count(routingID: bobID)
        XCTAssertEqual(queuedCount, 1)

        // Replaying the same signed request (nonce reuse) is refused.
        let replay = try await perform(.POST, "api/send", headers: sendHeaders, body: ByteBuffer(bytes: [UInt8](envelopeData)))
        XCTAssertEqual(replay.status, .unauthorized)

        // Inbox fetch via signed GET with query string canonicalization.
        let inboxPath = "/api/inbox?limit=10"
        let inbox = try await perform(.GET, "api/inbox?limit=10", headers: try apiHeaders(bob, method: "GET", path: inboxPath))
        XCTAssertEqual(inbox.status, .ok, "\(inbox.body.string)")
        let page = try JSONDecoder().decode(APIInboxResponse.self, from: Data(inbox.body.readableBytesView))
        XCTAssertEqual(page.envelopes.map(\.id), [envelope.id])

        // Status queued, then ack, then status acked.
        let statusBody = try JSONEncoder().encode(RelayStatusRequest(ids: [envelope.id]))
        let queued = try await perform(.POST, "api/status", headers: try apiHeaders(alice, method: "POST", path: "/api/status", body: statusBody), body: ByteBuffer(bytes: [UInt8](statusBody)))
        XCTAssertEqual(queued.status, .ok, "\(queued.body.string)")
        let queuedResults = try JSONDecoder().decode(RelayStatusResults.self, from: Data(queued.body.readableBytesView))
        XCTAssertEqual(queuedResults.results.first?.state, .queued)

        let ackBody = try JSONEncoder().encode(RelayAck(ids: [envelope.id]))
        let ack = try await perform(.POST, "api/ack", headers: try apiHeaders(bob, method: "POST", path: "/api/ack", body: ackBody), body: ByteBuffer(bytes: [UInt8](ackBody)))
        XCTAssertEqual(ack.status, .ok, "\(ack.body.string)")
        let afterAck = await services.inbox.count(routingID: bobID)
        XCTAssertEqual(afterAck, 0)

        let acked = try await perform(.POST, "api/status", headers: try apiHeaders(alice, method: "POST", path: "/api/status", body: statusBody), body: ByteBuffer(bytes: [UInt8](statusBody)))
        let ackedResults = try JSONDecoder().decode(RelayStatusResults.self, from: Data(acked.body.readableBytesView))
        XCTAssertEqual(ackedResults.results.first?.state, .acked)

        // Stale timestamp refused.
        let stale = try apiHeaders(alice, method: "POST", path: "/api/status", body: statusBody, timestamp: Int64(Date().timeIntervalSince1970 * 1000) - 600_000)
        let staleRes = try await perform(.POST, "api/status", headers: stale, body: ByteBuffer(bytes: [UInt8](statusBody)))
        XCTAssertEqual(staleRes.status, .unauthorized)
    }
    func testQuotaOverrideAdminEndpoints() async throws {
        let read: HTTPHeaders = ["X-Admin-Token": "read-token"]
        let write: HTTPHeaders = ["X-Admin-Token": "write-token"]
        let target = String(repeating: "a", count: 64)
        let put = try await performJSON(
            .PUT, "admin/quotas/\(target)",
            ["maxInbox": 12, "maxInboxBytes": 4096, "maxPerSenderUnacked": 3, "dailyMessageLimit": 99],
            headers: write
        )
        XCTAssertEqual(put.status, .ok, "\(put.body.string)")
        let record = try isoDecoder().decode(QuotaOverrideRecord.self, from: Data(put.body.readableBytesView))
        XCTAssertEqual(record.routingID, target)
        XCTAssertEqual(record.maxInbox, 12)
        XCTAssertEqual(record.maxInboxBytes, 4096)
        XCTAssertEqual(record.dailyMessageLimit, 99)

        let list = try await perform(.GET, "admin/quotas", headers: read)
        XCTAssertEqual(list.status, .ok)
        XCTAssertTrue(list.body.string.contains(target))
        let forbidden = try await performJSON(.PUT, "admin/quotas/\(target)", ["maxInbox": 1], headers: read)
        XCTAssertEqual(forbidden.status, .unauthorized)
        let bad = try await performJSON(.PUT, "admin/quotas/not-a-routing-id", ["maxInbox": 1], headers: write)
        XCTAssertEqual(bad.status, .badRequest)
        let delete = try await perform(.DELETE, "admin/quotas/\(target)", headers: write)
        XCTAssertEqual(delete.status, .noContent)
        let deleteAgain = try await perform(.DELETE, "admin/quotas/\(target)", headers: write)
        XCTAssertEqual(deleteAgain.status, .notFound)
    }

}
