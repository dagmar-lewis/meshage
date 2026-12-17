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
    /// signed hello echo. Returns the mock socket.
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
        return socket
    }

    @Test func authSucceedsWithValidSignedHello() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let routingID = await services.hub.authedRoutingID(for: socket)
        let expected = Fingerprint.routingID(for: alice.publicBundle)
        #expect(routingID == expected)
        // Signed hello doubles as registration (PLAN §7).
        #expect(await services.hub.connectedRoutingIDs() == [expected])
        #expect(await services.registrations.isRegistered(expected))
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

        let delivered = await bobSocket.waitForFrames(2)
        #expect(delivered)
        let frames = await bobSocket.frames
        let received = try Envelope.decode(frames[1])
        #expect(received == message)
        // Live delivery does not fire the push hook (PLAN §8).
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 0)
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
        #expect(await aliceSocket.frameCount == 1) // no error frames
    }

    @Test func quotaErrorWhenInboxFull() async throws {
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

        #expect(await aliceSocket.frameCount == 2)
        let err = try TestSupport.relayError(from: await aliceSocket.frames[1])
        #expect(err.code == "quota")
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
        let done = await bobSocket.waitForFrames(4)
        #expect(done)
        let frames = await bobSocket.frames
        let received = try Envelope.decode(frames[1])
        let received2 = try Envelope.decode(frames[2])
        let sentinel = try Envelope.decode(frames[3])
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
        #expect(await bobSocket.frameCount == 1)
    }

    @Test func unsupportedTypesRejected() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        // typing / receipt are direct-transport-only (PLAN §5).
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .typing).encoded(), from: socket)
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .receipt).encoded(), from: socket)
        // A routed ack (with `to`) is also direct-transport-only.
        let bob = SoftwareIdentityKeystore()
        await services.hub.handleFrame(try TestSupport.signedEnvelope(from: alice, type: .ack, to: bob.publicBundle).encoded(), from: socket)

        #expect(await socket.frameCount == 4)
        let first = try TestSupport.relayError(from: await socket.frames[1])
        let second = try TestSupport.relayError(from: await socket.frames[2])
        let third = try TestSupport.relayError(from: await socket.frames[3])
        #expect(first.code == "unsupported-type")
        #expect(second.code == "unsupported-type")
        #expect(third.code == "unsupported-type")
    }

    @Test func unsignedRoutedMessageDropped() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let unsigned = Envelope(type: .msg, to: bob.publicBundle.base64, sender: alice.publicBundle.base64, body: Data("ct".utf8))
        await services.hub.handleFrame(try unsigned.encoded(), from: aliceSocket)

        let err = try TestSupport.relayError(from: await aliceSocket.frames[1])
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

        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "too-large")
    }

    @Test func malformedFrameRejected() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        await services.hub.handleFrame(Data("not an envelope".utf8), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[1])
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

        #expect(await socket.frameCount == 2)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "rate")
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

        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "rate")
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 1)
    }

    @Test func badRecipientRejected() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        let bad = try TestSupport.signedEnvelope(from: alice, type: .msg, to: nil, body: Data("x".utf8))
        await services.hub.handleFrame(try bad.encoded(), from: socket)
        let err = try TestSupport.relayError(from: await socket.frames[1])
        #expect(err.code == "bad-recipient")
    }

    @Test func secondHelloRejectedAfterAuth() async throws {
        let services = makeServices()
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)

        var hello = Envelope(type: .hello, sender: alice.publicBundle.base64, body: Data("anything".utf8))
        try hello.sign(with: alice)
        await services.hub.handleFrame(try hello.encoded(), from: socket)

        let err = try TestSupport.relayError(from: await socket.frames[1])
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
