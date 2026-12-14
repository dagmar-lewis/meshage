import Foundation
import Testing
@testable import PushGateway

/// The content-free payload shape (PLAN §8): fixed alert copy + background
/// flag, no custom data fields — pushes never carry message content.
@Suite struct PayloadTests {
    @Test func payloadIsContentFree() throws {
        let payload = PushPayloads.newMessage()
        let data = try JSONEncoder().encode(payload)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        // Root contains ONLY the "aps" key — no custom data fields.
        #expect(root?.keys.sorted() == ["aps"])

        let aps = root?["aps"] as? [String: Any]
        let alert = aps?["alert"] as? [String: Any]
        #expect(alert?["title"] as? String == "New message")
        #expect(alert?["body"] as? String == "Open to fetch")

        // Default sound and the background flag for wake-and-pull.
        #expect(aps?["sound"] as? String == "default")
        #expect((aps?["content-available"] as? NSNumber)?.intValue == 1)
    }
}
