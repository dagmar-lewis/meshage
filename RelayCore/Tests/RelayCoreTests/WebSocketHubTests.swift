import Crypto
import Foundation
import Logging
import MeshCore
import Testing
@testable import RelayCore

/// Full hub protocol coverage at actor level (no sockets): challenge → signed
/// hello auth, live routing, offline queueing + push hook, fetch-then-ack,
/// quota, rate limits, unsupported types. All envelopes are signed with real
/// `SoftwareIdentityKeystore` keys.
@Suite struct WebSocketHubTests {
    private let dir = TestSupport.tempDir()

    private func makeServices(
        mutate: @escaping (inout RelayConfig) -> Void = { _ in },
        push: PushNotifying? = nil,
        signedChallenge: Bool = false
    ) throws -> RelayCoreServices {
        try TestSupport.makeServices(dataDir: dir, mutate: mutate, push: push, signedChallenge: signedChallenge)
    }

    /// Drive the hub's auth handshake for one client: accept → challenge →
    /// signed hello echo (solving proof of work when demanded). Returns the
    /// mock socket with the handshake frames cleared, so per-test frame
    /// indices start at the first application frame (0).
    private func auth(
        _ hub: WebSocketHub,
        _ keystore: SoftwareIdentityKeystore,
        corruptSignature: Bool = false,
        echoWrongBody: Bool = false,
        omitPow: Bool = false
    ) async throws -> MockClientSocket {
        let socket = MockClientSocket()
        await hub.accept(socket: socket)
        #expect(await socket.waitForFrames(1))
        let challenge = try Envelope.decode(await socket.frames[0])
        #expect(challenge.type == .hello)

        var hello = RelayHandshake.hello(
            nonce: echoWrongBody ? Data("wrong".utf8) : (challenge.body ?? Data()),
            sender: keystore.publicBundle
        )
        if let difficulty = challenge.pow, !omitPow {
            let solution = try ProofOfWork.solve(
                challenge: challenge.body ?? Data(),
                subject: RelayHandshake.powSubject(for: keystore.publicBundle),
                difficulty: difficulty
            )
            hello.powNonce = solution.base64EncodedString()
        }
        try hello.sign(with: keystore)
        if corruptSignature {
            hello.sig = Data([0x30, 0x00])
        }
        await hub.handleFrame(try hello.encoded(), from: socket)
        // Only a successful handshake leaves welcome (+ notify) frames to
        // absorb; a refused one leaves challenge + error for the test to read.
        if await hub.authedRoutingID(for: socket) != nil {
            _ = await socket.waitForFrames(2)
            await TestSupport.wait()
            await socket.resetFrames()
        }
        return socket
    }

    @Test func authSucceedsWithValidSignedHello() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        _ = await socket.waitForFrames(1)
        let challenge = try Envelope.decode(await socket.frames[0])
        var hello = Envelope(type: .hello, sender: alice.publicBundle.base64, body: challenge.body)
        try hello.sign(with: alice)
        await services.hub.handleFrame(try hello.encoded(), from: socket)

        let routingID = await services.hub.authedRoutingID(for: socket)
        let expected = Fingerprint.routingID(for: alice.publicBundle)
        #expect(routingID == expected)
        // Signed hello doubles as registration (PLAN §7).
        #expect(await services.hub.connectedRoutingIDs() == [expected])
        #expect(await services.registrations.isRegistered(expected))
        // v5 welcome: every capability this relay speaks, no ICE without a public URL.
        #expect(await socket.waitForFrames(1))
        let welcome = try RelayFrame.decode(await socket.frames[1])
        guard case let .welcome(w) = welcome else {
            Issue.record("expected welcome, got \(welcome)")
            return
        }
        #expect(w.features.contains("pagination"))
        #expect(w.features.contains(RelayFeature.cursor))
        #expect(w.features.contains(RelayFeature.block))
        #expect(w.features.contains(RelayFeature.ephemeral))
        #expect(!w.features.contains(RelayFeature.identity))
        #expect(w.iceServers == nil)
    }

    @Test func authFailsWithCorruptSignatureAndCloses() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice, corruptSignature: true)
        #expect(await services.hub.authedRoutingID(for: socket) == nil)
        #expect(await socket.isClosed)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "auth")
    }

    @Test func authFailsWhenBodyDoesNotEchoChallenge() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice, echoWrongBody: true)
        #expect(await services.hub.authedRoutingID(for: socket) == nil)
        #expect(await socket.isClosed)
    }

    @Test func routesEnvelopeVerbatimToConnectedRecipient() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ciphertext".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)

        let delivered = await bobSocket.waitForFrames(1)
        #expect(delivered)
        let frames = await bobSocket.frames
        let received = try Envelope.decode(frames[0])
        #expect(received == message)
        // STORE FIRST (PLAN-v5 §4.2): even live delivery queues the envelope
        // until the recipient acks it after persisting.
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
        // Alice gets the durable confirmation — this is "sent", not the write.
        #expect(await aliceSocket.waitForFrames(1))
        guard case let .received(id) = try RelayFrame.decode(await aliceSocket.frames[0]) else {
            Issue.record("expected relayReceived")
            return
        }
        #expect(id == message.id)
        // No push for live delivery (PLAN §8).
        // Bob acks after persisting → the inbox row is deleted.
        await services.hub.handleFrame(try RelayFrame.ack(ids: [message.id]).encoded(), from: bobSocket)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
    }

    @Test func senderRetryIsIdempotentAndDoesNotDuplicate() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)

        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
        // Both attempts are confirmed (the retry re-confirms), no error frames.
        let frames = await aliceSocket.frames
        #expect(frames.count == 2) // 2 × relayReceived
        let confirmations = try frames.map { try RelayFrame.decode($0) }
        #expect(confirmations.allSatisfy { $0 == .received(id: message.id) })
    }

    @Test func queuesOfflineRecipientAndFiresPushHook() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: carol.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)

        let carolRoutingID = Fingerprint.routingID(for: carol.publicBundle)
        #expect(await services.inbox.count(routingID: carolRoutingID) == 1)
        #expect(await recorder.routingIDs == [carolRoutingID])
        // Alice's frames: relayReceived only — no error frames.
        #expect(await aliceSocket.waitForFrames(1))
        #expect(await aliceSocket.frameCount == 1)
        let confirmation = try RelayFrame.decode(await aliceSocket.frames[0])
        #expect(confirmation == .received(id: message.id))
    }

    @Test func sealedPreviewRidesThePushHook() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        // `conv` is signed; the preview is not (it rides outside the signature).
        var message = Envelope(type: .msg, to: carol.publicBundle.base64, conv: "conv-77", sender: alice.publicBundle.base64, body: Data("ct".utf8))
        try message.sign(with: alice)
        message.push = "sealed-preview-opaque"
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        // It was stored (so the signature survived the unsigned preview) and confirmed.
        #expect(await aliceSocket.waitForFrames(1))
        #expect(try RelayFrame.decode(await aliceSocket.frames[0]) == .received(id: message.id))

        let history = await recorder.history
        #expect(history.count == 1)
        let push = try #require(history.first)
        #expect(push.context == PushContext(preview: "sealed-preview-opaque", conv: "conv-77"))
    }

    @Test func pushIsCoalescedForBursts() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(mutate: { config in
            config.pushCoalesceSeconds = 60
        }, push: recorder)
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        for n in 1...3 {
            let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: carol.publicBundle, body: Data("\(n)".utf8))
            await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        }

        // Three queued, ONE push (first-since-drain), then the window suppresses.
        let carolRoutingID = Fingerprint.routingID(for: carol.publicBundle)
        #expect(await services.inbox.count(routingID: carolRoutingID) == 3)
        #expect(await recorder.routingIDs.count == 1)
    }

    @Test func pushFiresWhenASessionWithUndeliveredMailIsEvicted() async throws {
        // The half-open socket case: the write "succeeded" locally so no push
        // fired, but the phone is gone. Evicting the dead session must push.
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        #expect(await bobSocket.waitForFrames(1))
        #expect(await recorder.routingIDs.isEmpty) // delivered live: no push yet

        await services.hub.disconnect(socket: bobSocket)

        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await recorder.routingIDs == [bobRoutingID])
        #expect(await recorder.recorded.map { $0.1 } == [.alert])
    }

    @Test func unackedLiveCallFallsBackToAVoipPush() async throws {
        // The suspended-phone case: the call is written to a live socket that
        // the device no longer reads (no ack), so the caller would ring into
        // the void. After the fallback delay a VoIP push must go out.
        let recorder = RecordingPushNotifier()
        let services = try makeServices(mutate: { config in
            config.callPushFallbackSeconds = 0.05
        }, push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        #expect(await bobSocket.waitForFrames(1)) // delivered live
        #expect(await recorder.routingIDs.isEmpty) // no push yet

        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        var pushed = false
        for _ in 0..<40 where !pushed {
            await TestSupport.wait()
            pushed = await !recorder.routingIDs.isEmpty
        }
        #expect(pushed)
        #expect(await recorder.routingIDs == [bobRoutingID])
        #expect(await recorder.recorded.map { $0.1 } == [.voip])
    }

    @Test func ackedLiveCallGetsNoFallbackPush() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(mutate: { config in
            config.callPushFallbackSeconds = 0.05
        }, push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        #expect(await bobSocket.waitForFrames(1))
        await services.hub.handleFrame(try RelayFrame.ack(ids: [call.id]).encoded(), from: bobSocket)
        await TestSupport.wait()
        await TestSupport.wait()
        #expect(await recorder.routingIDs.isEmpty)
    }

    @Test func noPushOnEvictionWhenEverythingWasAcked() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        #expect(await bobSocket.waitForFrames(1))
        await services.hub.handleFrame(try RelayFrame.ack(ids: [message.id]).encoded(), from: bobSocket)

        await services.hub.disconnect(socket: bobSocket)
        await TestSupport.wait()
        #expect(await recorder.routingIDs.isEmpty)
    }

    @Test func evictionPushUsesVoIPWhileACallIsStillRinging() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(mutate: { config in
            config.callTTLSeconds = 60
        }, push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed-offer".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        #expect(await bobSocket.waitForFrames(1))

        await services.hub.disconnect(socket: bobSocket)
        #expect(await recorder.recorded.map { $0.1 } == [.voip])
    }

    @Test func quotaErrorCarriesRefAndRetryAfter() async throws {
        let services = try makeServices { config in
            config.maxInbox = 1
        }
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: carol.publicBundle, body: Data("1".utf8))
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: carol.publicBundle, body: Data("2".utf8))
        await services.hub.handleFrame(try first.encoded(), from: aliceSocket)
        await services.hub.handleFrame(try second.encoded(), from: aliceSocket)

        #expect(await aliceSocket.waitForFrames(2))
        let frames = await aliceSocket.frames
        let firstConfirmation = try RelayFrame.decode(frames[0])
        #expect(firstConfirmation == .received(id: first.id))
        let err = try TestSupport.relayError(from: frames[1])
        #expect(err.code == "quota")
        #expect(err.ref == second.id)
        #expect(err.retryAfterMs != nil)
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: carol.publicBundle)) == 1)
    }

    @Test func dropOldestEvictionKeepsTheNewestMail() async throws {
        let services = try makeServices { config in
            config.maxInbox = 2
            config.inboxEviction = .dropOldest
        }
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        var ids: [String] = []
        for n in 1...3 {
            let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: carol.publicBundle, body: Data("\(n)".utf8))
            ids.append(message.id)
            await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        }

        // All three confirmed, the inbox holds the last two.
        #expect(await aliceSocket.frameCount == 3)
        let queued = await services.inbox.fetchAll(routingID: Fingerprint.routingID(for: carol.publicBundle))
        #expect(queued.map(\.id) == [ids[1], ids[2]])
    }

    @Test func fetchStreamsQueuedEnvelopesAndDoneSentinel() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)

        // Alice queues two envelopes while Bob is offline.
        try await services.inbox.enqueue(routingID: bobRoutingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8)), maxInbox: 10)
        try await services.inbox.enqueue(routingID: bobRoutingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8)), maxInbox: 10)

        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try Envelope(type: .fetch).encoded(), from: bobSocket)

        // 2 queued + 1 sentinel.
        #expect(await bobSocket.waitForFrames(3))
        let frames = await bobSocket.frames
        let received = try Envelope.decode(frames[0])
        let received2 = try Envelope.decode(frames[1])
        let sentinel = try Envelope.decode(frames[2])
        #expect(received.body == Data("1".utf8))
        #expect(received2.body == Data("2".utf8))
        #expect(sentinel.type == .fetch)
        #expect(sentinel.body == Data("done".utf8))
        // Fetch leaves everything queued until acked.
        #expect(await services.inbox.count(routingID: bobRoutingID) == 2)
    }

    @Test func welcomeIsFollowedByPendingCountWhenMailIsWaiting() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        for n in 1...2 {
            try await services.inbox.enqueue(routingID: bobRoutingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("\(n)".utf8)), maxInbox: 10)
        }

        let bobSocket = MockClientSocket()
        await services.hub.accept(socket: bobSocket)
        _ = await bobSocket.waitForFrames(1)
        let challenge = try Envelope.decode(await bobSocket.frames[0])
        var hello = Envelope(type: .hello, sender: bob.publicBundle.base64, body: challenge.body)
        try hello.sign(with: bob)
        await services.hub.handleFrame(try hello.encoded(), from: bobSocket)

        // challenge, welcome, then relayNotify with the queued depth.
        #expect(await bobSocket.waitForFrames(3))
        let notify = try RelayFrame.decode(await bobSocket.frames[2])
        #expect(notify == .notify(pending: 2))
    }

    @Test func ackDeletesQueuedEnvelope() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)

        let queued = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8))
        try await services.inbox.enqueue(routingID: bobRoutingID, envelope: queued, maxInbox: 10)

        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try Envelope(type: .ack, id: queued.id).encoded(), from: bobSocket)

        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
        // No error frame in response to a successful bare ack.
        #expect(await bobSocket.frameCount == 0)
    }

    @Test func storedTypingAndRoutedAcksRejectedReceiptsRouted() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        // Typing as a STORED envelope is meaningless — it must go live-only.
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .typing).encoded(), from: socket)
        let typingErr = try TestSupport.relayError(from: await socket.frames[0])
        #expect(typingErr.code == "unsupported-type")

        // Routed acks (with `to`) are also direct-transport-only.
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .ack, to: bob.publicBundle).encoded(), from: socket)
        let ackErr = try TestSupport.relayError(from: await socket.frames[1])
        #expect(ackErr.code == "unsupported-type")

        // Sealed receipts ARE routed (opaque to the relay); offline recipient
        // → queued + confirmed like any envelope.
        let receipt = try TestSupport.signedEnvelope(from: alice, type: .receipt, to: bob.publicBundle, body: Data("sealed".utf8))
        await services.hub.handleFrame(try receipt.encoded(), from: socket)
        #expect(await socket.waitForFrames(3))
        #expect(try RelayFrame.decode(await socket.frames[2]) == .received(id: receipt.id))
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
    }

    @Test func unknownEnvelopeTypeIsRefusedNotStored() async throws {
        // A newer peer sends a type this relay does not know. Storing it would
        // only make the recipient re-fail; the sender is told plainly instead.
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        var envelope = Envelope(type: .unknown("hologram"), to: bob.publicBundle.base64, sender: alice.publicBundle.base64, body: Data("x".utf8))
        try envelope.sign(with: alice)
        await services.hub.handleFrame(try envelope.encoded(), from: socket)

        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "unsupported-type")
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 0)
    }

    @Test func unsignedRoutedMessageDropped() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let unsigned = Envelope(type: .msg, to: bob.publicBundle.base64, sender: alice.publicBundle.base64, body: Data("ct".utf8))
        await services.hub.handleFrame(try unsigned.encoded(), from: aliceSocket)

        let err = try TestSupport.relayError(from: await aliceSocket.frames[0])
        #expect(err.code == "bad-sig")
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 0)
    }

    @Test func oversizedFrameRejected() async throws {
        // Large enough for the signed hello (~450 bytes), far below the
        // 2 KiB message body — so it is the MESSAGE that is refused here.
        let services = try makeServices { config in
            config.maxMessageBytes = 1_024
        }
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let big = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data(repeating: 0xAB, count: 2048))
        await services.hub.handleFrame(try big.encoded(), from: socket)

        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "too-large")
    }

    @Test func malformedFrameRejected() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(Data("not an envelope".utf8), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "bad-envelope")
    }

    @Test func perIPRateLimitGatesMessages() async throws {
        let services = try makeServices { config in
            config.wsMessageBurstPerMinute = 1
        }
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8))
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8))
        await services.hub.handleFrame(try first.encoded(), from: socket)
        await services.hub.handleFrame(try second.encoded(), from: socket)

        #expect(await socket.waitForFrames(1))
        let frames = await socket.frames
        // First message was stored + confirmed; second hit the per-IP backstop.
        let confirmation = try RelayFrame.decode(frames[0])
        #expect(confirmation == .received(id: first.id))
        let err = try TestSupport.relayError(from: frames[1])
        #expect(err.code == "rate")
        #expect(err.ref == second.id)
        // First message was routed; second was dropped.
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 1)
    }

    @Test func dailyIdentityCapGatesMessages() async throws {
        let services = try makeServices { config in
            config.dailyMessageLimit = 1
        }
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8))
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8))
        await services.hub.handleFrame(try first.encoded(), from: socket)
        await services.hub.handleFrame(try second.encoded(), from: socket)

        #expect(await socket.waitForFrames(1))
        let frames = await socket.frames
        #expect(try RelayFrame.decode(frames[0]) == .received(id: first.id))
        let err = try TestSupport.relayError(from: frames[1])
        #expect(err.code == "rate")
        #expect(err.ref == second.id)
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 1)
    }

    @Test func badRecipientRejected() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let bad = try TestSupport.signedEnvelope(from: alice, type: .msg, to: nil, body: Data("x".utf8))
        await services.hub.handleFrame(try bad.encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "bad-recipient")
    }

    @Test func secondHelloRejectedAfterAuth() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        var hello = Envelope(type: .hello, sender: alice.publicBundle.base64, body: Data("anything".utf8))
        try hello.sign(with: alice)
        await services.hub.handleFrame(try hello.encoded(), from: socket)

        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "already-authed")
        #expect(!(await socket.isClosed))
    }

    @Test func disconnectRemovesRoutingEntry() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let routingID = Fingerprint.routingID(for: alice.publicBundle)
        #expect(await services.hub.connectedRoutingIDs() == [routingID])
        await services.hub.disconnect(socket: socket)
        #expect(await services.hub.connectedRoutingIDs().isEmpty)
        #expect(await services.hub.sessionCount() == 0)
    }

    // MARK: Auth deadline (RELAY_AUTH_TIMEOUT_SECONDS)

    @Test func unauthenticatedSocketClosedAfterAuthDeadline() async throws {
        let services = try makeServices { config in
            config.authTimeoutSeconds = 1
        }
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        #expect(await services.hub.sessionCount() == 1)
        #expect(await socket.waitForClosed(timeout: .seconds(4)), "unauthenticated socket was never evicted")
        #expect(await services.hub.sessionCount() == 0)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "auth")
    }

    @Test func authenticatedSocketSurvivesAuthDeadline() async throws {
        let services = try makeServices { config in
            config.authTimeoutSeconds = 1
        }
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        try? await Task.sleep(for: .seconds(1.5))
        #expect(!(await socket.isClosed), "an authenticated socket must not be evicted by the auth deadline")
        #expect(await services.hub.sessionCount() == 1)
    }

    // MARK: Relay identity and proof of work

    @Test func challengeIsSignedByTheRelayIdentity() async throws {
        let services = try makeServices(signedChallenge: true)
        let identity = try #require(services.identity)
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        #expect(await socket.waitForFrames(1))
        let challenge = try Envelope.decode(await socket.frames[0])

        // A client verifies it against its pin and gets the relay's bundle back.
        let bundle = try RelayHandshake.verifyChallenge(challenge, expectedNonce: challenge.body, pinned: identity.publicBundle)
        #expect(bundle == identity.publicBundle)
        // A different pin (an impostor relay) is refused.
        #expect(throws: RelayHandshakeError.identityChanged) {
            _ = try RelayHandshake.verifyChallenge(challenge, expectedNonce: challenge.body, pinned: SoftwareIdentityKeystore().publicBundle)
        }
        #expect(await services.hub.connectedRoutingIDs().isEmpty) // a challenge alone authenticates nobody
    }

    @Test func unsignedChallengeWithoutAnIdentity() async throws {
        let services = try makeServices()
        #expect(services.identity == nil)
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        #expect(await socket.waitForFrames(1))
        let challenge = try Envelope.decode(await socket.frames[0])
        #expect(challenge.sender == nil && challenge.sig == nil)
        #expect(try RelayHandshake.verifyChallenge(challenge, expectedNonce: challenge.body, pinned: nil) == nil)
    }

    @Test func identitySurvivesARestart() async throws {
        let first = try makeServices(signedChallenge: true)
        let second = try TestSupport.makeServices(dataDir: dir, signedChallenge: true)
        #expect(first.identity?.publicBundle == second.identity?.publicBundle)
    }

    @Test func powIsRequiredWhenConfigured() async throws {
        let services = try makeServices { config in
            config.powDifficulty = 6
        }
        let alice = SoftwareIdentityKeystore()

        // No solution → refused with the pow code and the socket closed.
        let refused = try await auth(services.hub, alice, omitPow: true)
        #expect(await services.hub.authedRoutingID(for: refused) == nil)
        #expect(await refused.isClosed)
        let err = try TestSupport.relayError(from: await refused.frames[1])
        #expect(err.code == "pow")

        // A solved hello goes through.
        let solved = try await auth(services.hub, alice)
        #expect(await services.hub.authedRoutingID(for: solved) == Fingerprint.routingID(for: alice.publicBundle))
    }

    @Test func wrongPowSolutionIsRefused() async throws {
        let services = try makeServices { config in
            config.powDifficulty = 8
        }
        let alice = SoftwareIdentityKeystore()
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        #expect(await socket.waitForFrames(1))
        let challenge = try Envelope.decode(await socket.frames[0])
        #expect(challenge.pow == 8)

        // A solution for a DIFFERENT subject (someone else's identity).
        let solution = try ProofOfWork.solve(
            challenge: challenge.body ?? Data(),
            subject: RelayHandshake.powSubject(for: SoftwareIdentityKeystore().publicBundle),
            difficulty: 8
        )
        var hello = RelayHandshake.hello(nonce: challenge.body ?? Data(), sender: alice.publicBundle, powNonce: solution)
        try hello.sign(with: alice)
        await services.hub.handleFrame(try hello.encoded(), from: socket)
        #expect(await services.hub.authedRoutingID(for: socket) == nil)
        #expect(await socket.isClosed)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "pow")
    }

    @Test func bannedIdentityCannotConnectOrSend() async throws {
        let services = try makeServices()
        let mallory = SoftwareIdentityKeystore()
        let malloryID = Fingerprint.routingID(for: mallory.publicBundle)
        await services.blocklist.ban(malloryID, reason: "spam")

        let socket = try await auth(services.hub, mallory)
        #expect(await services.hub.authedRoutingID(for: socket) == nil)
        #expect(await socket.isClosed)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "auth")
        #expect(err.detail == "banned")

        // Lifting the ban restores access.
        #expect(await services.blocklist.unban(malloryID))
        let restored = try await auth(services.hub, mallory)
        #expect(await services.hub.authedRoutingID(for: restored) == malloryID)
    }

    // MARK: Recipient blocklist

    @Test func blockedSenderIsConfirmedButNothingIsStoredOrPushed() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        // Bob blocks Alice over the authenticated socket.
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)
        await services.hub.handleFrame(try RelayFrame.block(ids: [aliceID]).encoded(), from: bobSocket)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)

        // Alice sees exactly what she would see for any stored message.
        #expect(await aliceSocket.waitForFrames(1))
        #expect(try RelayFrame.decode(await aliceSocket.frames[0]) == .received(id: message.id))
        // Nothing stored, nothing delivered, nothing pushed.
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
        #expect(await bobSocket.frameCount == 0)
        await TestSupport.wait()
        #expect(await recorder.routingIDs.isEmpty)
    }

    @Test func blockingPurgesTheSendersQueuedMail() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        for n in 1...3 {
            try await services.inbox.enqueue(routingID: bobRoutingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("\(n)".utf8)), maxInbox: 10)
        }
        #expect(await services.inbox.count(routingID: bobRoutingID) == 3)

        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try RelayFrame.block(ids: [aliceID]).encoded(), from: bobSocket)

        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
        #expect(await services.blocklist.blocked(recipient: bobRoutingID) == [aliceID])
        // No error frame in response to a successful block.
        #expect(await bobSocket.frameCount == 0)
    }

    @Test func unblockLiftsTheBlock() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try RelayFrame.block(ids: [aliceID]).encoded(), from: bobSocket)
        #expect(await services.blocklist.isBlocked(recipient: bobRoutingID, sender: aliceID))

        await services.hub.handleFrame(try RelayFrame.unblock(ids: [aliceID]).encoded(), from: bobSocket)
        #expect(!(await services.blocklist.isBlocked(recipient: bobRoutingID, sender: aliceID)))
        #expect(await services.blocklist.blocked(recipient: bobRoutingID).isEmpty)

        // Mail flows again.
        let aliceSocket = try await auth(services.hub, alice)
        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
    }

    @Test func malformedBlockIDsAreIgnored() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let routingID = Fingerprint.routingID(for: alice.publicBundle)

        await services.hub.handleFrame(try RelayFrame.block(ids: ["not-a-routing-id", "../../etc"]).encoded(), from: socket)
        #expect(await services.blocklist.blocked(recipient: routingID).isEmpty)
    }

    // MARK: Ephemeral (live-only) frames

    @Test func typingTravelsAsAnEphemeralFrameAndIsNeverStored() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let typing = try TestSupport.typingEnvelope(from: alice, to: bob.publicBundle)
        await services.hub.handleFrame(try RelayFrame.ephemeral(to: bob.publicBundle.base64, data: try typing.encoded()).encoded(), from: aliceSocket)

        // Bob receives the envelope bytes verbatim…
        #expect(await bobSocket.waitForFrames(1))
        #expect(try Envelope.decode(await bobSocket.frames[0]) == typing)
        // …but nothing is queued and the sender gets no confirmation to wait on.
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 0)
        await TestSupport.wait()
        #expect(await aliceSocket.frameCount == 0)
    }

    @Test func ephemeralToAnOfflineRecipientIsDroppedNotQueued() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let typing = try TestSupport.typingEnvelope(from: alice, to: carol.publicBundle)
        await services.hub.handleFrame(try RelayFrame.ephemeral(to: carol.publicBundle.base64, data: try typing.encoded()).encoded(), from: aliceSocket)

        await TestSupport.wait()
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: carol.publicBundle)) == 0)
        #expect(await recorder.routingIDs.isEmpty)
        #expect(await aliceSocket.frameCount == 0)
    }

    @Test func ephemeralRejectsAnythingButAValidTypingEnvelope() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        // A stored-class envelope smuggled through the live path.
        let msg = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("x".utf8))
        await services.hub.handleFrame(try RelayFrame.ephemeral(to: bob.publicBundle.base64, data: try msg.encoded()).encoded(), from: socket)
        #expect(try TestSupport.relayError(from: await socket.frames[0]).code == "bad-envelope")

        // Signed by someone other than the authenticated identity.
        let spoofed = try TestSupport.typingEnvelope(from: mallory, to: bob.publicBundle)
        await services.hub.handleFrame(try RelayFrame.ephemeral(to: bob.publicBundle.base64, data: try spoofed.encoded()).encoded(), from: socket)
        #expect(try TestSupport.relayError(from: await socket.frames[1]).code == "bad-envelope")

        // Addressed to someone other than the frame's `to`.
        let misaddressed = try TestSupport.typingEnvelope(from: alice, to: mallory.publicBundle)
        await services.hub.handleFrame(try RelayFrame.ephemeral(to: bob.publicBundle.base64, data: try misaddressed.encoded()).encoded(), from: socket)
        #expect(try TestSupport.relayError(from: await socket.frames[2]).code == "bad-envelope")

        // Nothing reached Bob under any of these.
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 0)
    }

    @Test func ephemeralFromABlockedSenderIsDroppedSilently() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try RelayFrame.block(ids: [Fingerprint.routingID(for: alice.publicBundle)]).encoded(), from: bobSocket)

        let typing = try TestSupport.typingEnvelope(from: alice, to: bob.publicBundle)
        await services.hub.handleFrame(try RelayFrame.ephemeral(to: bob.publicBundle.base64, data: try typing.encoded()).encoded(), from: aliceSocket)

        await TestSupport.wait()
        #expect(await bobSocket.frameCount == 0)
        #expect(await aliceSocket.frameCount == 0) // and no error either
    }

    // MARK: Welcome (PLAN-v5 §4.3)

    @Test func welcomeCarriesFeaturesAndTURNCredentials() async throws {
        let services = try makeServices { config in
            config.publicURL = "https://chat.example.com"
            config.turnSecret = "turnsekrit"
            config.turnTTLSeconds = 600
            config.pushGatewayURL = "http://push-gateway:8081"
        }
        let alice = SoftwareIdentityKeystore()
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        _ = await socket.waitForFrames(1)
        let challenge = try Envelope.decode(await socket.frames[0])
        var hello = Envelope(type: .hello, sender: alice.publicBundle.base64, body: challenge.body)
        try hello.sign(with: alice)
        await services.hub.handleFrame(try hello.encoded(), from: socket)

        #expect(await socket.waitForFrames(1))
        guard case let .welcome(w) = try RelayFrame.decode(await socket.frames[1]) else {
            Issue.record("expected welcome")
            return
        }
        #expect(w.features.contains("pagination"))
        #expect(w.features.contains("push"))
        #expect(w.features.contains(RelayFeature.preview))
        #expect(w.features.contains("turn"))
        #expect(w.heartbeatIntervalMs == 30_000)
        #expect(w.serverTimeMs > 0)
        let servers = try #require(w.iceServers)
        #expect(servers.count == 2)
        #expect(servers[0].urls == ["stun:chat.example.com:3478"])
        // TURN entry: expiry-timestamp username + HMAC credential the coturn
        // sidecar can validate with the same secret (draft-uberti-behave-turn-rest).
        let turn = servers[1]
        let expiry = try #require(Int64(turn.username ?? ""))
        #expect(expiry > Int64(Date().timeIntervalSince1970))
        let expectedCredential = HMACSHA1.authenticate(
            message: Data(turn.username!.utf8),
            key: Data("turnsekrit".utf8)
        ).base64EncodedString()
        #expect(turn.credential == expectedCredential)
        #expect(turn.urls.contains("turn:chat.example.com:3478?transport=udp"))
    }

    @Test func relayFrameBeforeAuthIsRejected() async throws {
        let services = try makeServices()
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        _ = await socket.waitForFrames(1)

        await services.hub.handleFrame(try RelayFrame.ack(ids: ["x"]).encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "auth")
    }

    @Test func relayPingIsAnsweredWithPong() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(try RelayFrame.ping.encoded(), from: socket)
        #expect(await socket.waitForFrames(1))
        #expect(try RelayFrame.decode(await socket.frames[0]) == .pong)
    }

    @Test func relayFetchPagesByCursorWithoutRepeatingTheHead() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        var ids: [String] = []
        for n in 1...5 {
            let envelope = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("\(n)".utf8))
            ids.append(envelope.id)
            try await services.inbox.enqueue(routingID: bobRoutingID, envelope: envelope, maxInbox: 10)
        }

        let bobSocket = try await auth(services.hub, bob)

        // Page 1.
        await services.hub.handleFrame(try RelayFrame.fetch(RelayFetchRequest(limit: 2)).encoded(), from: bobSocket)
        #expect(await bobSocket.waitForFrames(3))
        var frames = await bobSocket.frames
        #expect(try Envelope.decode(frames[0]).id == ids[0])
        #expect(try Envelope.decode(frames[1]).id == ids[1])
        var fetched = try RelayFrame.decode(frames[2])
        guard case let .fetched(remaining, cursor) = fetched, let firstCursor = cursor else {
            Issue.record("expected a fetched frame with a resume cursor, got \(fetched)")
            return
        }
        #expect(remaining == 3)

        // Page 2 — requested BEFORE any ack lands, exactly the client's old
        // re-fetch race. It must be the NEXT two envelopes, not the head again.
        await bobSocket.resetFrames()
        await services.hub.handleFrame(try RelayFrame.fetch(RelayFetchRequest(limit: 2, cursor: firstCursor)).encoded(), from: bobSocket)
        #expect(await bobSocket.waitForFrames(3))
        frames = await bobSocket.frames
        #expect(try Envelope.decode(frames[0]).id == ids[2])
        #expect(try Envelope.decode(frames[1]).id == ids[3])
        fetched = try RelayFrame.decode(frames[2])
        guard case let .fetched(remainingAfterTwo, secondCursor) = fetched, let secondCursor else {
            Issue.record("expected a second cursor, got \(fetched)")
            return
        }
        #expect(remainingAfterTwo == 1)

        // Last page: nothing left, no cursor.
        await bobSocket.resetFrames()
        await services.hub.handleFrame(try RelayFrame.fetch(RelayFetchRequest(limit: 2, cursor: secondCursor)).encoded(), from: bobSocket)
        #expect(await bobSocket.waitForFrames(2))
        frames = await bobSocket.frames
        #expect(try Envelope.decode(frames[0]).id == ids[4])
        #expect(try RelayFrame.decode(frames[1]) == .fetched(remaining: 0, cursor: nil))

        // Nothing was acked, so everything is still queued for the next
        // from-the-start fetch.
        #expect(await services.inbox.count(routingID: bobRoutingID) == 5)
    }

    @Test func relayAckDeletesBatch() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        var ids: [String] = []
        for n in 1...3 {
            let envelope = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("\(n)".utf8))
            try await services.inbox.enqueue(routingID: bobRoutingID, envelope: envelope, maxInbox: 10)
            ids.append(envelope.id)
        }

        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try RelayFrame.ack(ids: ids).encoded(), from: bobSocket)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
    }

    @Test func pushTokenRegistrationIsForwarded() async throws {
        let recorder = RecordingPushNotifier()
        let services = try makeServices(push: recorder)
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let token = RelayPushToken(kind: "voip", token: "feedface0011")
        await services.hub.handleFrame(try RelayFrame.pushToken(token).encoded(), from: socket)

        let routingID = Fingerprint.routingID(for: alice.publicBundle)
        let registered = await recorder.registeredTokens
        #expect(registered.count == 1)
        #expect(registered[0].0 == routingID)
        #expect(registered[0].1 == token)
    }

    @Test func serverToClientFramesFromClientAreRejected() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(try RelayFrame.received(id: "x").encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "unsupported-type")
    }

    // MARK: Metrics

    @Test func hubRecordsMetrics() async throws {
        let services = try makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("ct".utf8))
        await services.hub.handleFrame(try message.encoded(), from: aliceSocket)
        #expect(await bobSocket.waitForFrames(1))
        await services.hub.handleFrame(try RelayFrame.ack(ids: [message.id]).encoded(), from: bobSocket)
        await services.hub.handleFrame(Data("garbage".utf8), from: aliceSocket)

        let snapshot = services.metrics.snapshot()
        #expect(snapshot.counters["sessionsAuthenticated"] == 2)
        #expect(snapshot.counters["messagesRouted"] == 1)
        #expect(snapshot.counters["messagesDeliveredLive"] == 1)
        #expect(snapshot.counters["envelopesAcked"] == 1)
        #expect(snapshot.rejections["badEnvelope"] == 1)
        #expect(snapshot.histogramCounts["routeLatency"] == 1)
    }
}

/// XFF trust rules for client-IP resolution (PLAN-v5 §5.3).
@Suite struct TrustedProxyTests {
    @Test func loopbackAndPrivateRangesAreTrusted() {
        var config = RelayConfig()
        #expect(isTrustedProxy("127.0.0.1", config))
        #expect(isTrustedProxy("::1", config))
        #expect(isTrustedProxy("10.0.0.5", config))
        #expect(isTrustedProxy("192.168.1.24", config))
        #expect(isTrustedProxy("172.20.0.3", config))
        #expect(isTrustedProxy("172.32.0.3", config) == false)
        #expect(isTrustedProxy("fd7a:115c:a1e0::1", config))
        #expect(isTrustedProxy("fe80::1", config))
        // Public peers are never trusted.
        #expect(!isTrustedProxy("203.0.113.7", config))
        #expect(!isTrustedProxy("unknown", config))
        // Configured prefixes extend trust (e.g. CGNAT range).
        config.trustedProxyPrefixes = ["100.64."]
        #expect(isTrustedProxy("100.64.0.12", config))
    }
}
