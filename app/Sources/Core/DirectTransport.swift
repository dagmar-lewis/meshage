import MeshCore
import CryptoKit
import Foundation
import Network
import OSLog
import Security

// MARK: - WebSocket transport over URLSession (dial side, pinned cert)

/// `PeerTransport` over URLSessionWebSocketTask (ordered envelopes, JSON text frames).
final class WebSocketTransport: PeerTransport {
    private let task: URLSessionWebSocketTask
    private let queue = DispatchQueue(label: "app.meshage.ws")

    init(task: URLSessionWebSocketTask) {
        self.task = task
        task.resume()
    }

    func send(_ envelope: Envelope) async throws {
        let data = try envelope.encoded()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                self.task.send(.string(String(data: data, encoding: .utf8) ?? "")) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
    }

    func receive() async throws -> Envelope {
        let message: URLSessionWebSocketTask.Message = try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.task.receive { result in
                    switch result {
                    case let .success(message): cont.resume(returning: message)
                    case let .failure(error): cont.resume(throwing: error)
                    }
                }
            }
        }
        switch message {
        case let .string(text):
            guard let data = text.data(using: .utf8) else { throw MeshCoreError.transportClosed }
            return try Envelope.decode(data)
        case let .data(data):
            return try Envelope.decode(data)
        @unknown default:
            throw MeshCoreError.transportClosed
        }
    }

    func close() async {
        task.cancel(with: .goingAway, reason: nil)
    }

    /// Round-trip liveness probe (listener auto-replies pings).
    func ping() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                self.task.sendPing { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
    }
}

/// URLSession delegate implementing SPKI pinning (PLAN §4): the leaf cert's
/// SPKI must hash to the contact fingerprint; hostname is ignored by design.
final class PinningSessionDelegate: NSObject, URLSessionDelegate {
    let pinnedFingerprint: Data

    init(pinnedFingerprint: Data) {
        self.pinnedFingerprint = pinnedFingerprint
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let pin = Self.spkiSHA256(of: trust), pin == pinnedFingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// SHA-256 over the leaf cert's SPKI DER.
    static func spkiSHA256(of trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              let key = SecCertificateCopyKey(leaf),
              var raw = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            return nil
        }
        // Build SPKI DER: fixed P-256 header + point bytes.
        var der = Data([
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
        ])
        raw.removeFirst() // 0x04 point prefix already in header
        der.append(raw)
        return Data(SHA256.hash(data: der))
    }
}

/// `EndpointConnector` producing pinned-TLS WebSocket transports.
struct WSDialer: EndpointConnector {
    func connect(_ endpoint: Endpoint, pinnedFingerprint: Data) async throws -> any PeerTransport {
        var components = URLComponents()
        // Every direct endpoint is the peer's TLS listener (PLAN §4), whatever
        // the port — never plaintext.
        components.scheme = "wss"
        components.host = endpoint.host
        components.port = endpoint.port
        components.path = "/ws"
        guard let url = components.url else {
            throw MeshCoreError.invalidEndpoint(endpoint.displayString)
        }

        let delegate = PinningSessionDelegate(pinnedFingerprint: pinnedFingerprint)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: url)
        let transport = WebSocketTransport(task: task)

        // Liveness probe: a full ping/pong round trip proves TLS+WS came up
        // WITHOUT consuming any application frames (handshake protocol intact).
        try await MeshCore.withTimeout(.seconds(5)) {
            try await transport.ping()
        }
        return transport
    }
}

// MARK: - Direct listener (NWListener + TLS identity + WebSocket)

/// One accepted/dialed peer conversation session: mutual challenge handshake,
/// then ordered envelope exchange with dispatch to MessageService.
final class PeerSession: NSObject {
    let transport: any PeerTransport
    /// Expected fingerprint of the remote identity (nil = accept-then-verify:
    /// listener verifies against the TLS-captured fingerprint or the hello itself).
    var expectedFingerprint: Data?

    init(transport: any PeerTransport, expectedFingerprint: Data?) {
        self.transport = transport
        self.expectedFingerprint = expectedFingerprint
    }

    /// Mutually-authenticated handshake (PLAN §5 hello semantics):
    /// dialer sends hello(nonceA) → listener replies hello(nonceA‖nonceB, sig) →
    /// dialer proves possession with hello(nonceB, sig). Both sides verify the
    /// peer's fingerprint against what they pinned.

    /// Dialer-side handshake: opens with the challenge.
    func handshakeDialer(myBundle: IdentityPublicBundle, keystore: any IdentityKeystore) async throws -> IdentityPublicBundle {
        let nonceA = Self.randomHex()
        var open = Envelope(type: .hello, sender: myBundle.base64, body: Data(nonceA.utf8))
        // Opening challenge is unsigned; identity proof comes in step 3.
        try await transport.send(open)

        // 2. Peer replies: body = nonceA ‖ nonceB, signed. Tolerate any leading
        //    non-envelope frames (WS ping artifacts from URLSession clients).
        let reply = try await Self.receiveEnvelope(transport, expecting: "hello reply")
        guard reply.type == .hello,
              let replyBody = reply.body,
              let replyText = String(data: replyBody, encoding: .utf8) else {
            throw MeshCoreError.invalidEnvelope("expected hello reply")
        }
        let parts = replyText.split(separator: "|")
        guard parts.count == 2, parts[0] == nonceA else {
            throw MeshCoreError.invalidEnvelope("challenge mismatch")
        }
        let nonceB = String(parts[1])
        guard reply.verifySignature(), let peerBundle = reply.senderBundle else {
            throw MeshCoreError.missingSignature
        }
        try Self.verify(expectedFingerprint, peer: peerBundle)

        // 3. Sign their nonce back.
        var proof = Envelope(type: .hello, sender: myBundle.base64, body: Data(nonceB.utf8))
        try proof.sign(with: keystore)
        try await transport.send(proof)

        return peerBundle
    }

    /// Listener-side handshake: waits for the challenge, mirrors it.
    func handshakeListener(myBundle: IdentityPublicBundle, keystore: any IdentityKeystore) async throws -> IdentityPublicBundle {
        // Tolerate leading non-envelope frames: URLSessionWebSocketTask clients
        // emit ping/control frames whose bytes can surface as messages before
        // the hello arrives (observed as `00000000` on the simulator).
        let open = try await Self.receiveEnvelope(transport, expecting: "hello challenge")
        guard open.type == .hello, let openBody = open.body,
              let nonceA = String(data: openBody, encoding: .utf8) else {
            throw MeshCoreError.invalidEnvelope("expected hello challenge")
        }
        let nonceB = Self.randomHex()
        var reply = Envelope(
            type: .hello,
            sender: myBundle.base64,
            body: Data("\(nonceA)|\(nonceB)".utf8)
        )
        try reply.sign(with: keystore)
        try await transport.send(reply)

        let proof = try await Self.receiveEnvelope(transport, expecting: "identity proof")
        guard proof.type == .hello,
              proof.body == Data(nonceB.utf8),
              proof.verifySignature(),
              let peerBundle = proof.senderBundle else {
            throw MeshCoreError.missingSignature
        }
        try Self.verify(expectedFingerprint, peer: peerBundle)
        return peerBundle
    }

    /// Receive until a frame decodes as an envelope (bounded). Undecodable
    /// frames — control-frame artifacts, stray bytes — are skipped, not fatal.
    private static func receiveEnvelope(_ transport: any PeerTransport, expecting: String, maxSkips: Int = 12) async throws -> Envelope {
        for _ in 0...maxSkips {
            do {
                return try await transport.receive()
            } catch is DecodingError {
                continue
            } catch let error as MeshCoreError {
                if case .invalidEnvelope = error { continue }
                throw error
            }
        }
        throw MeshCoreError.invalidEnvelope("expected \(expecting): too many undecodable frames")
    }

    static func verify(_ expected: Data?, peer: IdentityPublicBundle) throws {
        guard let peerFp = peer.fingerprint else {
            throw MeshCoreError.invalidEnvelope("peer identity malformed")
        }
        if let expected, expected != peerFp {
            throw MeshCoreError.invalidEnvelope("identity does not match pinned fingerprint")
        }
    }

    static func randomHex() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// The one direct listener (PLAN §1: ONE listener, many ways to be reachable).
/// TLS with our identity; WebSocket framing; Bonjour advertising lives here too.
final class DirectListener {
    private var listener: NWListener?
    private let myBundle: @MainActor () -> IdentityPublicBundle
    private let keystore: @MainActor () -> any IdentityKeystore
    /// Called when a peer completes handshake on an inbound connection.
    let onSession: @MainActor (String, any PeerTransport) -> Void

    private let queue = DispatchQueue(label: "app.meshage.listener")

    init(
        myBundle: @escaping @MainActor () -> IdentityPublicBundle,
        keystore: @escaping @MainActor () -> any IdentityKeystore,
        onSession: @escaping @MainActor (String, any PeerTransport) -> Void
    ) {
        self.myBundle = myBundle
        self.keystore = keystore
        self.onSession = onSession
    }

    /// Start listening. `identity` must be resolved by the caller on the main
    /// actor before this call (local TLS identity must be set before listen).
    func start(identity: SecIdentity?, port: UInt16 = UInt16(ChatProtocol.defaultPort), advertiseAlias: String?, fingerprintHex: String) {
        let tlsOptions = NWProtocolTLS.Options()
        if let identity, let identityRef = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, identityRef)
        } else {
            // Every direct handshake will fail with NO_CERTIFICATE_SET — never
            // start silently broken.
            Logger(subsystem: "app.meshage", category: "listener")
                .error("starting WITHOUT a TLS identity; direct dials to this listener will fail")
        }

        let params = NWParameters(tls: tlsOptions)

        // WebSocket framing on the wire (matches URLSessionWebSocketTask clients).
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        do {
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? 47474)
            self.listener = listener

            if let alias = advertiseAlias {
                var txt = NWTXTRecord()
                txt["fp"] = fingerprintHex
                let fpPrefix = String(fingerprintHex.prefix(8))
                let service = NWListener.Service(name: "\(alias)~\(fpPrefix)", type: ChatProtocol.bonjourService, txtRecord: txt)
                listener.service = service
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        } catch {
            // Port busy / no TLS identity yet — relay path still works.
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.runSession(connection: connection)
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func runSession(connection: NWConnection) {
        // Inbound identity is bound at the application layer: the hello
        // signature's fingerprint must match a known contact (checked by the
        // onSession consumer). The TLS layer here mainly frames the channel.
        let session = NWWebSocketTransport(connection: connection)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let peer = PeerSession(transport: session, expectedFingerprint: nil)
            let myBundle = self.myBundle()
            let ks = self.keystore()
            do {
                let bundle = try await peer.handshakeListener(myBundle: myBundle, keystore: ks)
                guard let fp = bundle.fingerprint else { return }
                Logger(subsystem: "app.meshage", category: "listener").info("handshake ok from \(fp.hexString.prefix(16), privacy: .public)")
                self.onSession(fp.hexString, session)
            } catch {
                Logger(subsystem: "app.meshage", category: "listener").info("handshake failed: \(String(describing: error), privacy: .public)")
                connection.cancel()
            }
        }
    }
}

/// `PeerTransport` over an NWConnection with WebSocket framing (listener side).
final class NWWebSocketTransport: PeerTransport {
    private let connection: NWConnection
    private var receiveHandler: ((Result<Envelope, Error>) -> Void)?

    init(connection: NWConnection) {
        self.connection = connection
    }

    func send(_ envelope: Envelope) async throws {
        let data = try envelope.encoded()
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "envelope", metadata: [metadata])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    func receive() async throws -> Envelope {
        try await withCheckedThrowingContinuation { continuation in
            connection.receiveMessage { data, context, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data, let context else {
                    continuation.resume(throwing: MeshCoreError.transportClosed)
                    return
                }
                do {
                    continuation.resume(returning: try Envelope.decode(data))
                } catch {
                    // Debug instrumentation: show non-envelope frames verbatim.
                    Logger(subsystem: "app.meshage", category: "listener").debug("skipping non-envelope frame (\(data.count) bytes)")
                    continuation.resume(throwing: MeshCoreError.invalidEnvelope("undecodable frame"))
                }
            }
        }
    }

    func close() async {
        connection.cancel()
    }
}
