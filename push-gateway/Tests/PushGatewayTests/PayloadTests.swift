import Foundation
import Testing
@testable import PushGateway

/// Payload shapes (PLAN §8 / PLAN-v5 §5.5, decision D2): the content-free
/// knock, the alert carrying the sender's *sealed* preview (opaque to this
/// gateway — only the recipient's Notification Service Extension opens it),
/// and the sound-only VoIP ring.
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

        // Default sound and the background flag for wake-and-pull; no
        // mutable-content (nothing for the extension to do here).
        #expect(aps?["sound"] as? String == "default")
        #expect((aps?["content-available"] as? NSNumber)?.intValue == 1)
        #expect(aps?["mutable-content"] == nil)
    }

    @Test func alertWithPreviewCarriesSealedBlobAndMutableContent() throws {
        let payload = PushPayloads.sealedPreview("AAECAwQ=", conv: "conv-1")
        let data = try JSONEncoder().encode(payload)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        // Exactly three root keys: aps + preview + conv.
        #expect(root?.keys.sorted() == ["aps", "conv", "preview"])
        #expect(root?["preview"] as? String == "AAECAwQ=")
        #expect(root?["conv"] as? String == "conv-1")

        let aps = root?["aps"] as? [String: Any]
        let alert = aps?["alert"] as? [String: Any]
        // Fixed fallback copy — what the system shows if the extension fails
        // to open the preview.
        #expect(alert?["title"] as? String == "Meshage")
        #expect(alert?["body"] as? String == "New message")
        // mutable-content runs the Notification Service Extension (D2).
        #expect((aps?["mutable-content"] as? NSNumber)?.intValue == 1)
        #expect(aps?["sound"] as? String == "default")
        #expect((aps?["content-available"] as? NSNumber)?.intValue == 1)
    }

    @Test func alertWithPreviewOmitsConvWhenAbsent() throws {
        let payload = PushPayloads.sealedPreview("AAECAwQ=", conv: nil)
        let data = try JSONEncoder().encode(payload)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(root?.keys.sorted() == ["aps", "preview"])
    }

    @Test func voipPayloadCarriesConvAtRoot() throws {
        let payload = PushPayloads.incomingCall(conv: "conv-2")
        let data = try JSONEncoder().encode(payload)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        #expect(root?.keys.sorted() == ["aps", "conv"])
        #expect(root?["conv"] as? String == "conv-2")

        // Sound only — no alert, no badge (CallKit renders the call UI).
        let aps = root?["aps"] as? [String: Any]
        #expect(aps?.keys.sorted() == ["sound"])
        #expect(aps?["sound"] as? String == "default")
    }

    @Test func voipPayloadWithoutConvIsSoundOnly() throws {
        let payload = PushPayloads.incomingCall(conv: nil)
        let data = try JSONEncoder().encode(payload)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(root?.keys.sorted() == ["aps"])
    }

    @Test func payloadsStayWellUnderAPNsSizeLimits() throws {
        // Worst case: caps-sized preview and conv.
        let previewPayload = PushPayloads.sealedPreview(
            String(repeating: "A", count: PushPayloads.maxPreviewBytes),
            conv: String(repeating: "c", count: PushPayloads.maxConvBytes)
        )
        #expect(try JSONEncoder().encode(previewPayload).count < 4096)

        let voipPayload = PushPayloads.incomingCall(conv: String(repeating: "c", count: PushPayloads.maxConvBytes))
        #expect(try JSONEncoder().encode(voipPayload).count < 5120)
    }

    @Test func alertRequestsCollapseOnRoutingIDVoipDoesNot() {
        let routingID = String(repeating: "a", count: 64)
        let topic = "app.meshage"

        // Alert bursts coalesce per recipient (PLAN-v5 §5.5).
        #expect(PushRequests.newMessage(token: "t", topic: topic, routingID: routingID).headers["apns-collapse-id"] == routingID)
        #expect(PushRequests.sealedPreview("AA", conv: nil, token: "t", topic: topic, routingID: routingID).headers["apns-collapse-id"] == routingID)
        // Rings never coalesce — each must wake the device.
        let voip = PushRequests.incomingCall(token: "t", topic: topic, conv: nil)
        #expect(voip.headers["apns-collapse-id"] == nil)

        // VoIP expires immediately (never deliver a stale ring); alerts keep
        // the existing fire-once expiration (0 = do not store or redeliver).
        #expect(PushRequests.newMessage(token: "t", topic: topic, routingID: routingID).headers["apns-expiration"] == "0")
        #expect(PushRequests.sealedPreview("AA", conv: nil, token: "t", topic: topic, routingID: routingID).headers["apns-expiration"] == "0")
        #expect(voip.headers["apns-expiration"] == "0")

        #expect(PushRequests.newMessage(token: "t", topic: topic, routingID: routingID).headers["apns-push-type"] == "alert")
        #expect(voip.headers["apns-push-type"] == "voip")
    }
}
