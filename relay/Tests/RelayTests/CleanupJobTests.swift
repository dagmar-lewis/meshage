import Crypto
import Foundation
import Logging
import MeshCore
import RelayCore
import XCTest
@testable import Relay

/// TTL sweep end-to-end through `CleanupJob.run` (PLAN §7).
final class CleanupJobTests: XCTestCase {
    func testSweepClearsExpiredInboxesAndBlobs() async throws {
        let dir = TestSupport.tempDir()
        let services = try TestSupport.makeServices(dataDir: dir)
        let alice = SoftwareIdentityKeystore()

        let routingID = "f" + String(repeating: "0", count: 63)
        let old = try TestSupport.signedEnvelope(from: alice, type: .msg, to: nil, body: Data("old".utf8))
        try await services.inbox.enqueue(routingID: routingID, envelope: old, maxInbox: 10, at: Date().addingTimeInterval(-30 * 86_400))
        let blobID = UUID().uuidString.lowercased()
        try await services.blobs.put(id: blobID, data: Data("old".utf8), maxBytes: 100, at: Date().addingTimeInterval(-30 * 86_400))

        await CleanupJob.run(services: services, logger: Logger(label: "cleanup-tests"))

        let remaining = await services.inbox.count(routingID: routingID)
        XCTAssertEqual(remaining, 0)
        do {
            _ = try await services.blobs.get(id: blobID, ttlDays: services.config.ttlDays)
            XCTFail("expected blob swept")
        } catch BlobError.notFound {
            // expected
        }
        try? FileManager.default.removeItem(at: dir)
    }
}
