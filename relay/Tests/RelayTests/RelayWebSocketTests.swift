import MeshCore
import Foundation
import Vapor
import XCTest
@testable import Relay

/// Real-socket coverage of the `/ws` route. The hub tests drive `WebSocketHub`
/// through in-memory `ClientSocket` doubles, which never reaches the frame
/// dispatch in `routes(_:)` — where text vs binary frames are decided. These
/// tests boot the real server and talk to it over a live WebSocket.
final class RelayWebSocketTests: XCTestCase {
    private var app: Application!
    private var services: RelayServices!
    private var dataDir: URL!
    private var port = 0

    override func setUp() async throws {
        dataDir = TestSupport.tempDir()
        // Ephemeral port on loopback, so the test server is never exposed.
        services = try TestSupport.makeServices(dataDir: dataDir) { config in
            config.hostname = "127.0.0.1"
            config.port = 0
        }
        app = try await Application.make(.testing)
        try await RelayEntryPoint.configure(app, services: services)
        app.environment.arguments = ["serve"]
        try await app.startup()
        port = app.http.server.shared.localAddress?.port ?? 0
        XCTAssertNotEqual(port, 0, "server did not report a listening port")
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        try? FileManager.default.removeItem(at: dataDir)
    }

    // MARK: Frame dispatch

    /// A frame sent as TEXT — how the iOS client sends every envelope — must
    /// reach the hub. Unauthenticated `fetch` is answered with the "auth" error.
    func testTextFrameReachesHub() async throws {
        let (socket, box) = try await connect()
        socket.sendText(try Envelope(type: .fetch).encoded())

        let frames = await box.waitUntil { $0.contains { Self.isRelayError($0, code: "auth") } }
        XCTAssertNotNil(frames, "a text frame was never answered — is onText registered on /ws?")
        try? await socket.close()
    }

    /// The same frame sent as BINARY is answered identically.
    func testBinaryFrameReachesHub() async throws {
        let (socket, box) = try await connect()
        socket.sendBinary(try Envelope(type: .fetch).encoded())

        let frames = await box.waitUntil { $0.contains { Self.isRelayError($0, code: "auth") } }
        XCTAssertNotNil(frames, "a binary frame was never answered")
        try? await socket.close()
    }

    // MARK: Full session

    /// The app's whole relay session rides text frames: challenge, signed hello,
    /// fetch. All three must work on a live socket, and the inbox must stream.
    func testTextFrameSessionAuthenticatesAndFetchesInbox() async throws {
        let keystore = SoftwareIdentityKeystore()
        let routingID = Fingerprint.routingID(for: keystore.publicBundle)

        // One queued envelope, so the fetch stream has content.
        let sender = SoftwareIdentityKeystore()
        let queued = try TestSupport.signedEnvelope(from: sender, type: .msg, to: keystore.publicBundle)
        try await services.inbox.enqueue(routingID: routingID, envelope: queued, maxInbox: 100)

        let (socket, box) = try await connect()

        // 1. Relay challenge.
        let opened = await box.waitUntil { !$0.isEmpty }
        let challenge = try Envelope.decode(XCTUnwrap(opened?.first, "relay sent no hello challenge"))
        XCTAssertEqual(challenge.type, .hello)
        let nonce = try XCTUnwrap(challenge.body)

        // 2. Signed echo — a TEXT frame.
        var hello = Envelope(type: .hello, sender: keystore.publicBundle.base64, body: nonce)
        try hello.sign(with: keystore)
        socket.sendText(try hello.encoded())
        let authed = await waitForConnection(routingID: routingID)
        XCTAssertTrue(authed, "signed hello over a text frame did not authenticate")

        // 3. Fetch — a TEXT frame — streams the queued envelope, then "done".
        socket.sendText(try Envelope(type: .fetch).encoded())
        let streamed = await box.waitUntil { frames in
            let ids = frames.compactMap { try? Envelope.decode($0).id }
            return ids.contains(queued.id) && frames.contains { Self.isDoneSentinel($0) }
        }
        XCTAssertNotNil(streamed, "authenticated text-frame session did not stream the inbox")
        try? await socket.close()
    }

    // MARK: Live-socket helpers

    /// Frames received on one live socket, in arrival order.
    private final class FrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = []

        func add(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            frames.append(data)
        }

        var snapshot: [Data] {
            lock.lock(); defer { lock.unlock() }
            return frames
        }

        /// Poll until `condition` holds over the frames received so far.
        /// Returns those frames, or nil on timeout.
        func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable ([Data]) -> Bool) async -> [Data]? {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let current = snapshot
                if condition(current) { return current }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
    }

    /// One live client connection to `/ws`.
    private struct LiveSocket {
        let ws: WebSocket
        func sendText(_ data: Data) { ws.send(String(decoding: data, as: UTF8.self)) }
        func sendBinary(_ data: Data) { ws.send(data) }
        func close() async throws { try await ws.close() }
    }

    private func connect() async throws -> (LiveSocket, FrameBox) {
        let box = FrameBox()
        // The socket only exists once the upgrade completes, so it is handed
        // over through the upgrade callback.
        let upgraded = app.eventLoopGroup.next().makePromise(of: WebSocket.self)
        WebSocket.connect(
            scheme: "ws", host: "127.0.0.1", port: port, path: "/ws",
            on: app.eventLoopGroup.next()
        ) { socket in
            // Runs on the event loop as the upgrade completes, so the handlers
            // are in place before any application frame can arrive.
            socket.onText { _, text in box.add(Data(text.utf8)) }
            socket.onBinary { _, buffer in box.add(Data(buffer.readableBytesView)) }
            upgraded.succeed(socket)
        }.cascadeFailure(to: upgraded)
        return (LiveSocket(ws: try await upgraded.futureResult.get()), box)
    }

    private func waitForConnection(routingID: String, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await services.hub.connectedRoutingIDs().contains(routingID) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private static func isRelayError(_ data: Data, code: String) -> Bool {
        (try? TestSupport.relayError(from: data))?.code == code
    }

    private static func isDoneSentinel(_ data: Data) -> Bool {
        guard let envelope = try? Envelope.decode(data) else { return false }
        return envelope.type == .fetch && envelope.body == Data("done".utf8)
    }
}
