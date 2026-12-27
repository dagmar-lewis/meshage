import MeshCore
import XCTest
@testable import Meshage

/// Calls tab data plumbing: `.callLog` rows are observed across conversations
/// newest-first and deleting one locally keeps conversation ordering sane.
@MainActor
final class CallsHistoryTests: XCTestCase {
    func testCallHistoryTracksCallLogsAndDeleteUpdatesConversation() async throws {
        let store = ChatStore(database: try AppDatabase.inMemory())
        let peer = SoftwareIdentityKeystore()
        let peerID = Fingerprint.routingID(for: peer.publicBundle)
        let contact = try XCTUnwrap(store.addContact(from: ContactCard(
            pub: peer.publicBundle.base64,
            alias: "Alice"
        )))
        let conv = try XCTUnwrap(store.conversation(peerRoutingID: contact.routingID))
        XCTAssertEqual(contact.routingID, peerID)

        func callJSON(_ log: CallLog) -> String {
            let data = try! JSONEncoder().encode(log)
            return String(data: data, encoding: .utf8)!
        }
        let first = Message(
            id: "call-first",
            conv: conv.id,
            senderRoutingID: peerID,
            seq: 0,
            ts: 1_700_000_000_000,
            kind: .callLog,
            text: nil,
            attachmentJSON: nil,
            callJSON: callJSON(CallLog(video: false, state: .completed, durationMs: 65_000)),
            direction: "out",
            state: "delivered",
            receivedAt: 1_700_000_000
        )
        let second = Message(
            id: "call-second",
            conv: conv.id,
            senderRoutingID: peerID,
            seq: 0,
            ts: 1_700_000_100_000,
            kind: .callLog,
            text: nil,
            attachmentJSON: nil,
            callJSON: callJSON(CallLog(video: true, state: .missed, durationMs: 0)),
            direction: "in",
            state: "delivered",
            receivedAt: 1_700_000_100
        )
        store.appendCallLog(convID: conv.id, message: first)
        store.appendCallLog(convID: conv.id, message: second)

        try await waitUntil("store observes both call logs") {
            store.callHistory.map(\.id) == ["call-second", "call-first"]
        }
        let latestCall = try XCTUnwrap(store.callHistory.first?.callLog)
        XCTAssertTrue(latestCall.video)
        XCTAssertEqual(latestCall.state, .missed)
        let lastAfterSecond = try XCTUnwrap(store.conversation(id: conv.id)?.lastMessageAt)
        XCTAssertEqual(lastAfterSecond, second.ts / 1000, accuracy: 0.001)

        store.deleteCallLog(id: second.id)
        try await waitUntil("deleting a call log removes it from history") {
            store.callHistory.map(\.id) == ["call-first"]
        }
        XCTAssertNil(store.message(id: second.id))
        let remaining = try XCTUnwrap(store.message(id: first.id))
        XCTAssertEqual(remaining.kind, .callLog)
        let lastAfterDelete = try XCTUnwrap(store.conversation(id: conv.id)?.lastMessageAt)
        XCTAssertEqual(lastAfterDelete, first.ts / 1000, accuracy: 0.001)
    }
}
