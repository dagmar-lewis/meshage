import MeshCore
import Foundation
import Logging
import Testing
@testable import Relay

/// Full hub protocol coverage at actor level (no sockets): challenge → signed
/// hello auth, live routing, offline queueing + push hook, fetch-then-ack,
/// quota, rate limits, unsupported types. All envelopes are signed with real
/// `SoftwareIdentityKeystore` keys.
@Suite struct WebSocketHubTests {
    private let dir = TestSupport.tempDir()

    private func makeServices(mutate: (inout RelayConfig) -> Void = { _ in }, push: PushNotifying? = nil) -> RelayServices {
        TestSupport.makeServices(dataDir: dir, mutate: mutate, push: push)
    }

    /// Drive the hub's auth handshake for one client: accept → challenge →
    /// signed hello echo. Returns the mock socket with the challenge and the
    /// post-auth welcome frame cleared, so per-test frame indices start at
    /// the first application frame (0).
    private func auth(_ hub: WebSocketHub, _ keystore: SoftwareIdentityKeystore, corruptSignature: Bool = false, echoWrongBody: Bool = false) async throws -> MockClientSocket {
        let socket = MockClientSocket()
        await hub.accept(socket: socket)
        let gotChallenge = await socket.waitForFrames(1)
        #expect(gotChallenge)
        let challenge = try Envelope.decode(await socket.frames[0])
        #expect(challenge.type == .hello)

        var hello = Envelope(
            type: .hello,
            sender: keystore.publicBundle.base64,
            body: echoWrongBody ? Data("wrong".utf8) : challenge.body
        )
        try hello.sign(with: keystore)
        if corruptSignature {
            hello.sig = Data([0x30, 0x00])
        }
        await hub.handleFrame(try hello.encoded(), from: socket)
        if !corruptSignature, !echoWrongBody {
            // v5 welcome (PLAN-v5 §4.3) — absorbed here, asserted in its own tests.
            _ = await socket.waitForFrames(2)
            await socket.resetFrames()
        }
        return socket
    }

    @Test func authSucceedsWithValidSignedHello() async throws {
        let services = makeServices()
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
        // v5 welcome: pagination only by default (no public URL → no ICE).
        #expect(await socket.waitForFrames(1))
        let welcome = try RelayFrame.decode(await socket.frames[1])
        guard case let .welcome(w) = welcome else {
            Issue.record("expected welcome, got \(welcome)")
            return
        }
        #expect(w.features == ["pagination"])
        #expect(w.iceServers == nil)
    }

    @Test func authFailsWithCorruptSignatureAndCloses() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice, corruptSignature: true)
        #expect(await services.hub.authedRoutingID(for: socket) == nil)
        #expect(await socket.isClosed)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "auth")
    }

    @Test func authFailsWhenBodyDoesNotEchoChallenge() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice, echoWrongBody: true)
        #expect(await services.hub.authedRoutingID(for: socket) == nil)
        #expect(await socket.isClosed)
    }

    @Test func routesEnvelopeVerbatimToConnectedRecipient() async throws {
        let services = makeServices()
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
        let services = makeServices()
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
        let services = makeServices(push: recorder)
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

    @Test func pushIsCoalescedForBursts() async throws {
        let recorder = RecordingPushNotifier()
        let services = makeServices(push: recorder) { config in
            config.pushCoalesceSeconds = 60
        }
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

    @Test func quotaErrorCarriesRefAndRetryAfter() async throws {
        let services = makeServices { config in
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

    @Test func fetchStreamsQueuedEnvelopesAndDoneSentinel() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)

        // Alice queues two envelopes while Bob is offline.
        let inbox = services.inbox
        try await inbox.enqueue(routingID: bobRoutingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8)), maxInbox: 10)
        try await inbox.enqueue(routingID: bobRoutingID, envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8)), maxInbox: 10)

        let bobSocket = try await auth(services.hub, bob)
        let fetch = Envelope(type: .fetch)
        await services.hub.handleFrame(try fetch.encoded(), from: bobSocket)

        // 2 queued + 1 sentinel.
        let done = await bobSocket.waitForFrames(3)
        #expect(done)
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

    @Test func ackDeletesQueuedEnvelope() async throws {
        let services = makeServices()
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

    @Test func typingAndRoutedAcksRejectedReceiptsRouted() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        // typing is direct-transport-only (PLAN §5).
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .typing).encoded(), from: socket)
        let typingErr = try TestSupport.relayError(from: await socket.frames[0])
        #expect(typingErr.code == "unsupported-type")

        // Routed acks (with `to`) are also direct-transport-only.
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .ack, to: bob.publicBundle).encoded(), from: socket)
        let ackErr = try TestSupport.relayError(from: await socket.frames[1])
        #expect(ackErr.code == "unsupported-type")

        // Sealed receipts ARE routed since PLAN-v5 §6.3 (opaque to the relay);
        // offline recipient → queued + confirmed like any envelope.
        let receipt = try TestSupport.signedEnvelope(from: alice, type: .receipt, to: bob.publicBundle, body: Data("sealed".utf8))
        await services.hub.handleFrame(try receipt.encoded(), from: socket)
        #expect(await socket.waitForFrames(3))
        #expect(try RelayFrame.decode(await socket.frames[2]) == .received(id: receipt.id))
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
    }

    @Test func unsignedRoutedMessageDropped() async throws {
        let services = makeServices()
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
        let services = makeServices { config in
            config.maxMessageBytes = 64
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
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(Data("not an envelope".utf8), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "bad-envelope")
    }

    @Test func perIPRateLimitGatesMessages() async throws {
        let services = makeServices { config in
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
        let services = makeServices { config in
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
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let bad = try TestSupport.signedEnvelope(from: alice, type: .msg, to: nil, body: Data("x".utf8))
        await services.hub.handleFrame(try bad.encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "bad-recipient")
    }

    @Test func secondHelloRejectedAfterAuth() async throws {
        let services = makeServices()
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
        let services = makeServices()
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
        let services = makeServices { config in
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
        let services = makeServices { config in
            config.authTimeoutSeconds = 1
        }
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        try? await Task.sleep(for: .seconds(1.5))
        #expect(!(await socket.isClosed), "an authenticated socket must not be evicted by the auth deadline")
        #expect(await services.hub.sessionCount() == 1)
    }

    // MARK: Relay control frames (PLAN-v5 §4.3)

    @Test func welcomeCarriesFeaturesAndTURNCredentials() async throws {
        let services = makeServices { config in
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
        let services = makeServices()
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        _ = await socket.waitForFrames(1)

        await services.hub.handleFrame(try RelayFrame.ack(ids: ["x"]).encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "auth")
    }

    @Test func relayPingIsAnsweredWithPong() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(try RelayFrame.ping.encoded(), from: socket)
        #expect(await socket.waitForFrames(1))
        #expect(try RelayFrame.decode(await socket.frames[0]) == .pong)
    }

    @Test func relayFetchPagesAndReportsRemaining() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        let inbox = services.inbox
        for n in 1...3 {
            try await inbox.enqueue(
                routingID: bobRoutingID,
                envelope: TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("\(n)".utf8)),
                maxInbox: 10
            )
        }

        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try RelayFrame.fetch(RelayFetchRequest(limit: 2)).encoded(), from: bobSocket)

        // 2 envelopes + fetched(remaining: 1); everything stays queued.
        #expect(await bobSocket.waitForFrames(3))
        let frames = await bobSocket.frames
        let first = try Envelope.decode(frames[0])
        let second = try Envelope.decode(frames[1])
        #expect([first, second].map(\.body).allSatisfy { $0 != nil })
        #expect(try RelayFrame.decode(frames[2]) == .fetched(remaining: 1))
        #expect(await services.inbox.count(routingID: bobRoutingID) == 3)
    }

    @Test func relayAckDeletesBatch() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        let inbox = services.inbox
        var ids: [String] = []
        for n in 1...3 {
            let envelope = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("\(n)".utf8))
            try await inbox.enqueue(routingID: bobRoutingID, envelope: envelope, maxInbox: 10)
            ids.append(envelope.id)
        }

        let bobSocket = try await auth(services.hub, bob)
        await services.hub.handleFrame(try RelayFrame.ack(ids: ids).encoded(), from: bobSocket)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 0)
    }

    @Test func pushTokenRegistrationIsForwarded() async throws {
        let recorder = RecordingPushNotifier()
        let services = makeServices(push: recorder)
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
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(try RelayFrame.received(id: "x").encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[0])
        #expect(err.code == "unsupported-type")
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

/// TTL sweep end-to-end through `CleanupJob.run` (PLAN §7).
@Suite struct CleanupJobTests {
    @Test func sweepClearsExpiredInboxesAndBlobs() async throws {
        let dir = TestSupport.tempDir()
        var config = RelayConfig()
        config.dataDir = dir.path
        config.ttlDays = 7
        let services = RelayServices(config: config, logger: Logger(label: "cleanup-tests"))

        let alice = SoftwareIdentityKeystore()
        let routingID = "f" + String(repeating: "0", count: 63)
        let old = try TestSupport.signedEnvelope(from: alice, type: .msg, to: nil, body: Data("old".utf8))
        try await services.inbox.enqueue(routingID: routingID, envelope: old, maxInbox: 10, at: Date().addingTimeInterval(-30 * 86_400))
        let blobID = UUID().uuidString.lowercased()
        try await services.blobs.put(id: blobID, data: Data("old".utf8), maxBytes: 100, at: Date().addingTimeInterval(-30 * 86_400))

        await CleanupJob.run(services: services, logger: Logger(label: "cleanup-tests"))

        #expect(await services.inbox.count(routingID: routingID) == 0)
        do {
            _ = try await services.blobs.get(id: blobID, ttlDays: config.ttlDays)
            Issue.record("expected blob swept")
        } catch BlobError.notFound {
            // expected
        }
    }
}
