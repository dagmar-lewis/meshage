import Testing
import Foundation
@testable import MeshCore

/// Relay control frame codec (PLAN-v5 §4.3): single-key JSON frames, round
/// trip both directions, deterministic decode order, envelope frames rejected.
@Suite struct RelayFrameTests {

    @Test func receivedRoundTrip() throws {
        let frame = RelayFrame.received(id: "ABC-123")
        let decoded = try RelayFrame.decode(try frame.encoded())
        #expect(decoded == frame)
        let json = String(data: try frame.encoded(), encoding: .utf8)!
        #expect(json.contains("\"relayReceived\":\"ABC-123\""))
    }

    @Test func errorFrameCarriesRefAndRetryAfter() throws {
        let frame = RelayFrame.error(RelayErrorNotice(code: "rate", ref: "ENV-1", detail: "slow down", retryAfterMs: 30_000))
        let decoded = try RelayFrame.decode(try frame.encoded())
        guard case let .error(notice) = decoded else {
            Issue.record("wrong frame: \(decoded)")
            return
        }
        #expect(notice.knownCode == .rate)
        #expect(notice.ref == "ENV-1")
        #expect(notice.retryAfterMs == 30_000)
        #expect(notice.isRetryable)
    }

    @Test func errorFrameWireCompatibleWithLegacyParsing() throws {
        // Old clients/tests parse {"relayError": code, "detail": ...}.
        let data = try RelayFrame.error(RelayErrorNotice(code: "quota", detail: "inbox full")).encoded()
        struct Legacy: Codable { let relayError: String; let detail: String }
        let legacy = try JSONDecoder().decode(Legacy.self, from: data)
        #expect(legacy.relayError == "quota")
        #expect(legacy.detail == "inbox full")
    }

    @Test func welcomeRoundTrip() throws {
        let welcome = RelayWelcome(
            heartbeatIntervalMs: 30_000,
            serverTimeMs: 1_700_000_000_000,
            features: ["push", "pagination"],
            iceServers: [RelayICEServer(urls: ["stun:relay.example:3478"]),
                         RelayICEServer(urls: ["turn:relay.example:3478?transport=udp"],
                                        username: "1700000000:u",
                                        credential: "hmacb64")]
        )
        let decoded = try RelayFrame.decode(try RelayFrame.welcome(welcome).encoded())
        #expect(decoded == .welcome(welcome))
    }

    @Test func ackAndFetchRoundTrip() throws {
        #expect(try RelayFrame.decode(try RelayFrame.ack(ids: ["a", "b"]).encoded()) == .ack(ids: ["a", "b"]))
        #expect(try RelayFrame.decode(try RelayFrame.fetch(RelayFetchRequest(limit: 100)).encoded())
            == .fetch(RelayFetchRequest(limit: 100)))
        #expect(try RelayFrame.decode(try RelayFrame.fetch(RelayFetchRequest(limit: 100, cursor: "c")).encoded())
            == .fetch(RelayFetchRequest(limit: 100, cursor: "c")))
    }

    @Test func notifyFetchedPingPongRoundTrip() throws {
        #expect(try RelayFrame.decode(try RelayFrame.notify(pending: 12).encoded()) == .notify(pending: 12))
        #expect(try RelayFrame.decode(try RelayFrame.fetched(remaining: 0).encoded()) == .fetched(remaining: 0))
        #expect(try RelayFrame.decode(try RelayFrame.pushToken(RelayPushToken(kind: "voip", token: "tok")).encoded())
            == .pushToken(RelayPushToken(kind: "voip", token: "tok")))
        #expect(try RelayFrame.decode(try RelayFrame.ping.encoded()) == .ping)
        #expect(try RelayFrame.decode(try RelayFrame.pong.encoded()) == .pong)
    }

    @Test func unknownFrameRejected() {
        #expect(throws: (any Error).self) {
            try RelayFrame.decode(Data("{\"unknownKey\":1}".utf8))
        }
        #expect(throws: (any Error).self) {
            try RelayFrame.decode(Data("not json".utf8))
        }
    }

    @Test func envelopesAndRelayFramesAreDistinguishable() throws {
        // A relay frame must NOT decode as an envelope and vice versa — the
        // client tries one codec then the other.
        let keystore = SoftwareIdentityKeystore()
        var envelope = Envelope(type: .msg, sender: keystore.publicBundle.base64, body: Data("x".utf8))
        try envelope.sign(with: keystore)
        #expect(throws: (any Error).self) {
            try RelayFrame.decode(try envelope.encoded())
        }
        let frame = RelayFrame.ping
        #expect(throws: (any Error).self) {
            try Envelope.decode(try frame.encoded())
        }
    }
}
