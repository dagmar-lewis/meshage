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
        #expect(try RelayFrame.decode(try RelayFrame.fetched(remaining: 0).encoded()) == .fetched(remaining: 0, cursor: nil))
        #expect(try RelayFrame.decode(try RelayFrame.pushToken(RelayPushToken(kind: "voip", token: "tok")).encoded())
            == .pushToken(RelayPushToken(kind: "voip", token: "tok")))
        #expect(try RelayFrame.decode(try RelayFrame.ping.encoded()) == .ping)
        #expect(try RelayFrame.decode(try RelayFrame.pong.encoded()) == .pong)
    }

    @Test func fetchedCarriesResumeCursor() throws {
        let frame = RelayFrame.fetched(remaining: 250, cursor: "2026-12-26T10:00:00.000Z-ABC.envelope")
        let decoded = try RelayFrame.decode(try frame.encoded())
        #expect(decoded == frame)
        let json = String(data: try frame.encoded(), encoding: .utf8)!
        #expect(json.contains("\"cursor\""))
    }

    @Test func legacyFetchedWithoutCursorStillDecodes() throws {
        // A relay too old to page emits {"relayFetched":{"remaining":3}}.
        let decoded = try RelayFrame.decode(Data("{\"relayFetched\":{\"remaining\":3}}".utf8))
        #expect(decoded == .fetched(remaining: 3, cursor: nil))
    }

    @Test func blockAndUnblockRoundTrip() throws {
        #expect(try RelayFrame.decode(try RelayFrame.block(ids: ["a", "b"]).encoded()) == .block(ids: ["a", "b"]))
        #expect(try RelayFrame.decode(try RelayFrame.unblock(ids: ["a"]).encoded()) == .unblock(ids: ["a"]))
        let json = String(data: try RelayFrame.block(ids: ["a"]).encoded(), encoding: .utf8)!
        #expect(json == "{\"relayBlock\":{\"ids\":[\"a\"]}}")
    }

    @Test func ephemeralRoundTrip() throws {
        let frame = RelayFrame.ephemeral(to: "recipient-b64", data: Data("signed-envelope".utf8))
        let decoded = try RelayFrame.decode(try frame.encoded())
        #expect(decoded == frame)
        // Server-to-client ephemeral mail is forwarded as the raw envelope
        // bytes, never wrapped — so a client must not see relayEphemeral inbound.
        let json = String(data: try frame.encoded(), encoding: .utf8)!
        #expect(json.contains("\"relayEphemeral\""))
    }

    @Test func powErrorCodeMapsAndIsNotRetryable() {
        let notice = RelayErrorNotice(code: "pow")
        #expect(notice.knownCode == .pow)
        #expect(!notice.isRetryable)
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
    @Test func newControlFramesRoundTrip() throws {
        let status = RelayFrame.status(RelayStatusRequest(ids: ["a", "b"]))
        #expect(try RelayFrame.decode(try status.encoded()) == status)
        let results = RelayFrame.statusResult([
            RelayStatusResult(id: "a", state: .queued, expiresAtMs: 1_700_000_000_000),
            RelayStatusResult(id: "b", state: .acked),
            RelayStatusResult(id: "c", state: .expired, expiresAtMs: 1),
            RelayStatusResult(id: "d", state: .evicted),
            RelayStatusResult(id: "e", state: .unknown),
        ])
        #expect(try RelayFrame.decode(try results.encoded()) == results)

        let payloads = [Data("one".utf8), Data("two".utf8)]
        let batch = RelayFrame.batch(payloads)
        #expect(try RelayFrame.decode(try batch.encoded()) == batch)
        #expect(try RelayFrame.decode(try RelayFrame.allow(ids: ["a"]).encoded()) == .allow(ids: ["a"]))
        #expect(try RelayFrame.decode(try RelayFrame.unallow(ids: ["a"]).encoded()) == .unallow(ids: ["a"]))

        let prefs = RelayPushPrefs(alertPush: false, mutedConversations: ["c1", "c2"])
        #expect(try RelayFrame.decode(try RelayFrame.pushPrefs(prefs).encoded()) == .pushPrefs(prefs))
        let report = RelayReportRequest(accused: String(repeating: "a", count: 64), messageIDs: ["m1"], reason: "spam")
        #expect(try RelayFrame.decode(try RelayFrame.report(report).encoded()) == .report(report))
        #expect(try RelayFrame.decode(try RelayFrame.reportAck(id: "r1").encoded()) == .reportAck(id: "r1"))
    }

    @Test func welcomeLimitsRoundTripAndLegacyDecode() throws {
        let limits = RelayLimits(
            maxMessageBytes: 1_048_576,
            maxBlobBytes: 26_214_400,
            maxInbox: 500,
            maxInboxBytes: 52_428_800,
            maxPerSenderUnacked: 100,
            ttlDays: 7,
            callTTLSeconds: 120,
            blobDeleteAfterFetchSeconds: 3600,
            powDifficulty: 0
        )
        let welcome = RelayWelcome(heartbeatIntervalMs: 30_000, serverTimeMs: 123, features: ["limits"], limits: limits)
        #expect(try RelayFrame.decode(try RelayFrame.welcome(welcome).encoded()) == .welcome(welcome))
        // A welcome from an old relay (no `limits` key) still decodes with nil.
        let legacy = try RelayFrame.decode(Data("{\"relayWelcome\":{\"features\":[],\"heartbeatIntervalMs\":0,\"serverTimeMs\":1}}".utf8))
        guard case let .welcome(old) = legacy else {
            Issue.record("expected welcome")
            return
        }
        #expect(old.limits == nil)
    }

}
