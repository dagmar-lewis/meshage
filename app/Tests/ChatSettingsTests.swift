import MeshCore
import XCTest
@testable import Meshage

/// Chat settings: mute deadlines/labels, disappearing presets, and the store
/// operations behind pin, mute, rename and clear chat.
@MainActor
final class ChatSettingsTests: XCTestCase {
    func testMuteDeadlinesAndValueLabels() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(ChatMuteOption.hour.deadline(from: now), now.timeIntervalSince1970 + 3600)
        XCTAssertEqual(ChatMuteOption.eightHours.deadline(from: now), now.timeIntervalSince1970 + 8 * 3600)
        XCTAssertEqual(ChatMuteOption.day.deadline(from: now), now.timeIntervalSince1970 + 86_400)
        XCTAssertEqual(ChatMuteOption.week.deadline(from: now), now.timeIntervalSince1970 + 604_800)
        XCTAssertEqual(ChatMuteOption.always.deadline(from: now), Conversation.mutedForever)

        XCTAssertEqual(ChatSettingsView.muteValue(until: 0, now: now), "Off")
        XCTAssertEqual(ChatSettingsView.muteValue(until: now.timeIntervalSince1970 - 1, now: now), "Off")
        XCTAssertEqual(ChatSettingsView.muteValue(until: Conversation.mutedForever, now: now), "Always")
        let timed = ChatSettingsView.muteValue(
            until: ChatMuteOption.day.deadline(from: now),
            now: now
        )
        XCTAssertTrue(timed.hasPrefix("Until "), "expected a deadline label, got \(timed)")
    }

    func testDisappearingTitles() {
        XCTAssertEqual(ChatSettingsView.disappearTitle(seconds: 0), "Off")
        XCTAssertEqual(ChatSettingsView.disappearTitle(seconds: 3600), "1 hour")
        XCTAssertEqual(ChatSettingsView.disappearTitle(seconds: 86_400), "1 day")
        XCTAssertEqual(ChatSettingsView.disappearTitle(seconds: 604_800), "7 days")
        XCTAssertEqual(ChatSettingsView.disappearTitle(seconds: 7200), "On")
    }

    func testChatSettingsStoreOperationsPreservePreferencesOnClear() throws {
        let store = try ChatStore(database: try AppDatabase.inMemory())
        let peer = SoftwareIdentityKeystore()
        let contact = try XCTUnwrap(store.addContact(from: ContactCard(
            pub: peer.publicBundle.base64,
            alias: "Alice"
        )))
        let conv = try XCTUnwrap(store.conversation(peerRoutingID: contact.routingID))

        store.setPinned(convID: conv.id, pinned: true)
        let muteUntil = ChatMuteOption.week.deadline()
        store.setMuted(convID: conv.id, until: muteUntil)
        store.setDisappearSeconds(convID: conv.id, seconds: 86_400)
        store.setDraft(convID: conv.id, draft: "unsent")
        store.appendSystem(convID: conv.id, id: "sys-1", text: "hello", incoming: false, ts: 1_000)

        var updated = try XCTUnwrap(store.conversation(id: conv.id))
        XCTAssertTrue(updated.isPinned)
        XCTAssertTrue(updated.isMuted)
        XCTAssertEqual(updated.mutedUntil, muteUntil)
        XCTAssertEqual(updated.disappearSeconds, 86_400)
        XCTAssertEqual(updated.draft, "unsent")
        XCTAssertEqual(store.messages(in: conv.id).count, 1)

        // Unmute ends the mute; clearing removes messages/draft but keeps the
        // chat and its preferences.
        store.setMuted(convID: conv.id, until: 0)
        store.clearMessages(convID: conv.id)
        store.setDraft(convID: conv.id, draft: nil)
        updated = try XCTUnwrap(store.conversation(id: conv.id))
        XCTAssertFalse(updated.isMuted)
        XCTAssertTrue(updated.isPinned)
        XCTAssertEqual(updated.disappearSeconds, 86_400)
        XCTAssertNil(updated.draft)
        XCTAssertEqual(updated.unreadCount, 0)
        XCTAssertTrue(store.messages(in: conv.id).isEmpty)
        XCTAssertNotNil(store.contact(routingID: contact.routingID))

        // Rename from chat settings is local and wins for display.
        store.renameContact(routingID: contact.routingID, to: "My Alice")
        XCTAssertEqual(store.contact(routingID: contact.routingID)?.displayName, "My Alice")
        store.renameContact(routingID: contact.routingID, to: nil)
        XCTAssertEqual(store.contact(routingID: contact.routingID)?.displayName, "Alice")
    }
}
