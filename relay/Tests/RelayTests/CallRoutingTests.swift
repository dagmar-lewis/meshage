import MeshCore
import Foundation
import Testing
@testable import Relay

/// Call signaling rides the relay exactly like `.msg` (M6): opaque signed
/// ciphertext routed live or queued offline + push hook. The relay never
/// learns it is a call — these tests assert the wire behavior only.
@Suite struct CallRoutingTests {
    private let dir = TestSupport.tempDir()

    private func auth(_ hub: WebSocketHub, _ keystore: SoftwareIdentityKeystore) async throws -> MockClientSocket {
        let socket = MockClientSocket()
        await hub.accept(socket: socket)
        _ = await socket.waitForFrames(1)
        let challenge = try Envelope.decode(await socket.frames[0])
        var hello = Envelope(type: .hello, sender: keystore.publicBundle.base64, body: challenge.body)
        try hello.sign(with: keystore)
        await hub.handleFrame(try hello.encoded(), from: socket)
        // Drop challenge + v5 welcome (PLAN-v5 §4.3) so indices start at app frames.
        _ = await socket.waitForFrames(2)
        await socket.resetFrames()
        return socket
    }

    @Test func routesCallEnvelopeVerbatimToConnectedRecipient() async throws {
        let services = TestSupport.makeServices(dataDir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobSocket = try await auth(services.hub, bob)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed-offer".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)

        // Bob's socket: the call is the first application frame.
        #expect(await bobSocket.waitForFrames(1))
        let delivered = try Envelope.decode(await bobSocket.frames[0])
        #expect(delivered == call)
        // STORE FIRST (PLAN-v5 §4.2): the call is queued even though Bob is
        // live, so a dead socket can never swallow an offer; Alice's call
        // signals are still confirmed to her socket.
        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobRoutingID) == 1)
        #expect(await aliceSocket.waitForFrames(1))
        #expect(try RelayFrame.decode(await aliceSocket.frames[0]) == .received(id: call.id))
    }

    @Test func queuesCallEnvelopeOfflineAndFiresVoIPPush() async throws {
        let push = RecordingPushNotifier()
        let services = TestSupport.makeServices(dataDir: dir, push: push)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        let call = try TestSupport.signedEnvelope(from: alice, type: .call, to: bob.publicBundle, body: Data("sealed-offer".utf8))
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)

        let bobRoutingID = Fingerprint.routingID(for: bob.publicBundle)
        let queued = await services.inbox.fetchAll(routingID: bobRoutingID)
        #expect(queued.map(\.id) == [call.id])
        // Calls wake the device with the VoIP push kind (M6).
        #expect(await push.recorded.map { $0.0 } == [bobRoutingID])
        #expect(await push.recorded.map { $0.1 } == [.voip])
    }

    @Test func rejectsUnsignedCallEnvelope() async throws {
        let services = TestSupport.makeServices(dataDir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)

        var call = Envelope(type: .call, to: bob.publicBundle.base64, sender: alice.publicBundle.base64, body: Data("x".utf8))
        try call.sign(with: alice)
        call.sig = Data([0x30, 0x00]) // corrupt

        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        let err = try TestSupport.relayError(from: await aliceSocket.frames[0])
        #expect(err.code == "bad-sig")
    }
}
