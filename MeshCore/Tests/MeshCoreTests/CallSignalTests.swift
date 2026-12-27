import Foundation
import Testing
@testable import MeshCore

/// Call-signaling coverage (M6): seal/open round-trip in the dedicated call
/// context, envelope sign/verify with the `.call` type, staleness rule, SDP
/// fingerprint binding helpers, and context separation from message bodies.
@Suite struct CallSignalTests {
    private func signal(_ kind: CallSignal.Kind) -> CallSignal {
        CallSignal(
            callID: "11111111-2222-3333-4444-555555555555",
            kind: kind,
            media: .init(video: kind != .hangup),
            ts: 1_700_000_000_000,
            sdp: kind == .offer || kind == .answer ? "v=0\no=- 1 2 IN IP4 127.0.0.1\na=fingerprint:sha-256 AB:CD:EF" : nil,
            dtls: kind == .offer || kind == .answer ? "AB:CD:EF" : nil
        )
    }

    @Test func sealOpenRoundTrip() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        for kind in [CallSignal.Kind.offer, .answer, .ringing, .ice, .hangup, .reject, .busy] {
            let body = try alice.sealCallSignal(signal(kind), to: bob.publicBundle)
            let opened = try bob.openCallSignal(body)
            #expect(opened == signal(kind))
        }
    }

    @Test func unknownKindDecodesLeniently() throws {
        // A newer peer's signal kind still opens; the sender's message is
        // readable and the kind is preserved for future handling.
        let json = #"{"callID":"c-1","kind":"video-upgrade","media":{"video":true},"ts":1700000000000}"#
        let decoded = try JSONDecoder().decode(CallSignal.self, from: Data(json.utf8))
        #expect(decoded.kind == .unknown("video-upgrade"))
        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(CallSignal.self, from: reencoded)
        #expect(roundTripped.kind == .unknown("video-upgrade"))
        #expect(roundTripped.callID == "c-1")
    }

    @Test func wrongRecipientCannotOpen() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let eve = TestFactory.keystore()
        let body = try alice.sealCallSignal(signal(.offer), to: bob.publicBundle)
        #expect(throws: Error.self) { try eve.openCallSignal(body) }
    }

    @Test func messageContextCannotOpenCallBody() throws {
        // The call context is distinct from the message context — a call body
        // opened with the message info (or vice versa) must fail.
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let payload = try JSONEncoder().encode(signal(.offer))
        let messageBody = try alice.seal(payload, to: bob.publicBundle, info: ChatCiphersuite.info("message"))
        #expect(throws: Error.self) { try bob.openCallSignal(Data(messageBody.base64.utf8)) }

        let callBody = try alice.sealCallSignal(signal(.offer), to: bob.publicBundle)
        let sealed = SealedBody(base64: String(decoding: callBody, as: UTF8.self))!
        #expect(throws: Error.self) {
            try bob.open(sealed, info: ChatCiphersuite.info("message"))
        }
    }

    @Test func callEnvelopeSignsAndVerifies() throws {
        let alice = TestFactory.keystore()
        let bob = TestFactory.keystore()
        let body = try alice.sealCallSignal(signal(.offer), to: bob.publicBundle)
        var envelope = Envelope(
            type: .call,
            to: bob.publicBundle.base64,
            sender: alice.publicBundle.base64,
            body: body
        )
        try envelope.sign(with: alice)
        #expect(envelope.verifySignature())
        #expect(envelope.senderBundle?.fingerprint == alice.publicBundle.fingerprint)

        envelope.body?.append(0x00)
        #expect(!envelope.verifySignature())
    }

    @Test func staleOffersAreDetected() {
        let now: Int64 = 1_700_000_000_000
        var fresh = signal(.offer)
        fresh.ts = now - 5_000 // 5s old
        #expect(!fresh.isStaleOffer(nowMs: now))

        var old = signal(.offer)
        old.ts = now - Int64(ChatProtocol.staleCallSeconds + 10) * 1000
        #expect(old.isStaleOffer(nowMs: now))

        var hangup = signal(.hangup)
        hangup.ts = 0 // hangups are never "stale offers"
        #expect(!hangup.isStaleOffer(nowMs: now))
    }

    @Test func dtlsFingerprintParsing() {
        let sdp = "v=0\no=- 1 2 IN IP4 127.0.0.1\na=fingerprint:sha-256 AB:CD:EF:01\na=sendrecv\n"
        #expect(CallSignal.dtlsFingerprint(inSDP: sdp) == "AB:CD:EF:01")
        #expect(CallSignal.dtlsFingerprint(inSDP: "v=0\na=sendrecv") == nil)
        #expect(CallSignal.sdpMatchesFingerprint(sdp, expected: "ab:cd:ef:01"))
        #expect(!CallSignal.sdpMatchesFingerprint(sdp, expected: "11:22:33"))
        // No fingerprint lines at all → fail closed.
        #expect(!CallSignal.sdpMatchesFingerprint("v=0\na=sendrecv\n", expected: "AB:CD:EF:01"))
        // Multiple fingerprint lines (audio+video m-lines) must ALL match.
        let two = "a=fingerprint:sha-256 AB:CD\na=fingerprint:sha-256 AB:CD\n"
        #expect(CallSignal.sdpMatchesFingerprint(two, expected: "AB:CD"))
        let mismatched = "a=fingerprint:sha-256 AB:CD\na=fingerprint:sha-256 99:88\n"
        #expect(!CallSignal.sdpMatchesFingerprint(mismatched, expected: "AB:CD"))
    }

    @Test func crlfSDPFingerprintsMatch() {
        // Real WebRTC SDPs use CRLF line endings — the fingerprint parser
        // must not leave a trailing \r on the hex.
        let crlf = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\na=fingerprint:sha-256 AB:CD:EF:01\r\na=sendrecv\r\n"
        #expect(CallSignal.dtlsFingerprint(inSDP: crlf) == "AB:CD:EF:01")
        #expect(CallSignal.sdpMatchesFingerprint(crlf, expected: "AB:CD:EF:01"))
        #expect(CallSignal.sdpMatchesFingerprint(crlf, expected: "ab:cd:ef:01"))
        #expect(!CallSignal.sdpMatchesFingerprint(crlf, expected: "11:22:33:44"))
    }
}
