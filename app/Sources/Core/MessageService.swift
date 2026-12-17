import MeshCore
import Combine
import CryptoKit
import Foundation
import OSLog

/// A live, authenticated direct session to one contact.
struct DirectSession {
    let routingID: String
    let transport: any PeerTransport
    let receiveLoop: Task<Void, Never>
}

/// The app's messaging orchestrator (PLAN §3–§6, §9):
/// send = seal → sign → direct-first (last-good, race) → relay fallback;
/// receive = verify → dedupe → seq classify → decrypt → persist → ack/receipt.
@MainActor
final class MessageService: ObservableObject {
    let store: ChatStore
    let identity: IdentityManager
    /// Call-signaling sink (M6) — set by the composition root at startup.
    /// `weak` because AppEnvironment owns both services.
    weak var calls: CallService?

    @Published private(set) var relayState: RelayConnectionState = .idle
    @Published private(set) var reachability: [String: ReachabilityState] = [:]
    @Published private(set) var typingFrom: Set<String> = []

    var relayClient: RelayClient?
    let blob: BlobService
    private var directSessions: [String: DirectSession] = [:]
    private var listener: DirectListener?
    private let connector = WSDialer()
    private var subscriptions = Set<AnyCancellable>()
    private var typingTimers: [String: Task<Void, Never>] = [:]

    /// Dial bookkeeping — what worked, per contact (PLAN §3 last-good).
    private var lastGood: [String: Endpoint] = [:]

    private var myRoutingID: String { identity.routingID }

    init(store: ChatStore, identity: IdentityManager) {
        self.store = store
        self.identity = identity
        self.blob = BlobService(store: store, identity: identity)
    }

    /// SHA-256 bridge (CryptoKit on Apple; avoids importing Crypto at call sites).
    private enum CryptoKitSHA256 {
        static func hash(data: Data) -> Data {
            Data(CryptoKit.SHA256.hash(data: data))
        }
    }

    // MARK: Startup

    func start() {
        startRelay()
        startListener()
    }

    func startRelay() {
        guard let urlString = store.setting("relay.url"), let url = URL(string: urlString) else { return }
        let client = RelayClient(
            url: url,
            keystore: { [identity] in identity.keystore }
        ) { [weak self] envelope in
            Task { await self?.handleIncoming(envelope, via: .relay) }
        }
        relayClient = client
        blob.relay = client
        client.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.relayState = state
            }
            .store(in: &subscriptions)
        client.connect()
        Task { try? await client.register() }
    }

    /// Called on foregrounding (`scenePhase == .active`): iOS kills sockets
    /// when an app is suspended, and without this the app stayed offline
    /// until manually relaunched. If a relay is configured but not live,
    /// reconnect now — `RelayClient` also auto-retries with backoff.
    func ensureConnected() {
        guard store.setting("relay.url") != nil else { return }
        guard let relay = relayClient else {
            startRelay()
            return
        }
        if relayState != .connected && relayState != .connecting {
            print("meshage-relay: foreground reconnect (\(relayState))")
            relay.connect()
        }
    }

    func startListener() {
        let listener = DirectListener(
            myBundle: { [identity] in identity.bundle },
            keystore: { [identity] in identity.keystore }
        ) { [weak self] routingID, transport in
            self?.registerDirectSession(routingID: routingID, transport: transport)
        }
        self.listener = listener
        Task {
            let tlsIdentity = await identity.ensureTLSIdentity()
            listener.start(
                identity: tlsIdentity,
                advertiseAlias: identity.alias.isEmpty ? "chat" : identity.alias,
                fingerprintHex: identity.fingerprint.hexString
            )
        }
    }

    // MARK: Send

    func send(convID: String, text: String) async {
        await sendPayload(InnerPayload(text: text), kind: .text, convID: convID, text: text, attachmentJSON: nil)
    }

    /// Send an image attachment: encrypt → upload blob → announce metadata E2E.
    /// A placeholder bubble shows the moment the user picks media (M5 UX);
    /// it swaps to the real message on success or flips to failed on error.
    /// `caption` rides inside the sealed payload alongside the attachment.
    func sendAttachment(convID: String, data: Data, name: String, mimeType: String, caption: String? = nil) async {
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity,
              !contact.isBlocked else { return }

        let blobID = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let meta = AttachmentMeta(
            blobID: blobID,
            name: name,
            mimeType: mimeType,
            size: data.count,
            sha256: attachmentSHA256(data: data, peer: peerBundle, blobID: blobID)
        )
        let placeholderID = "att-\(blobID)"
        let placeholder = Message(
            id: placeholderID,
            conv: convID,
            senderRoutingID: myRoutingID,
            seq: 0, // real seq allocated after upload (ratchet order preserved)
            ts: now * 1000,
            kind: .attachment,
            text: nil,
            attachmentJSON: (try? JSONEncoder().encode(meta)).flatMap { String(data: $0, encoding: .utf8) },
            callJSON: nil,
            direction: "out",
            state: MessageDeliveryState.sending.rawValue,
            receivedAt: now
        )
        var placeholderMessage = placeholder
        if let caption, !caption.isEmpty { placeholderMessage.text = caption }
        store.commitAttachmentPlaceholder(convID: convID, message: placeholderMessage)

        do {
            try await blob.upload(data, blobID: blobID, peer: peerBundle, progressKey: placeholderID)
        } catch {
            // Blob upload is the attachment prerequisite; without it there is
            // nothing to announce. (Direct chunk streaming is M5 scope.)
            // os_log (not print) — visible in `log show` for simctl-launched apps.
            Logger(subsystem: "app.meshage", category: "send")
                .error("blob upload failed: \(String(describing: error), privacy: .public)")
            store.markMessageState(messageID: placeholderID, state: .failed)
            Haptics.error()
            return
        }

        var payload = InnerPayload(attachment: meta)
        if let caption, !caption.isEmpty { payload.text = caption }
        let captionText = (caption?.isEmpty == false) ? caption : nil
        await sendPayload(
            payload, kind: .attachment, convID: convID,
            text: captionText,
            attachmentJSON: placeholder.attachmentJSON,
            replacingPlaceholder: placeholderID
        )
    }

    /// The SHA-256 of the *ciphertext* — what the receiver verifies before decrypting.
    private func attachmentSHA256(data: Data, peer: IdentityPublicBundle, blobID: String) -> String {
        guard let key = try? identity.agreementSource.blobKey(with: peer, blobID: blobID),
              let ciphertext = try? BlobCrypto.encrypt(data, key: key) else { return "" }
        return Data(CryptoKitSHA256.hash(data: ciphertext)).hexString
    }

    private func sendPayload(
        _ payload: InnerPayload, kind: Message.Kind, convID: String,
        text: String?, attachmentJSON: String?,
        replacingPlaceholder placeholderID: String? = nil
    ) async {
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity else { return }
        guard !contact.isBlocked else { return }

        // 1. Allocate seq; stored send chain = key of the last message sent
        //    (nil = first message in this direction).
        guard let (seq, previousChain) = store.reserveOutgoing(convID: convID) else { return }
        guard let session = try? identity.session(with: peerBundle, context: myRoutingID) else { return }
        let chainKey = previousChain.map(PairwiseSession.nextChainKey) ?? session.initialChainKey

        // 2. Seal + sign.
        guard let body = try? session.seal(payload: payload, chainKey: chainKey) else {
            store.releaseOutgoing(convID: convID, previousChain: previousChain)
            return
        }
        var envelope = Envelope(
            type: .msg,
            to: peerBundle.base64,
            conv: convID,
            seq: seq,
            ts: Int(Date().timeIntervalSince1970 * 1000),
            sender: identity.bundle.base64,
            body: body
        )
        try? envelope.sign(with: identity.keystore)

        let message = Message(
            id: envelope.id,
            conv: convID,
            senderRoutingID: myRoutingID,
            seq: seq,
            ts: Double(envelope.ts ?? 0),
            kind: kind,
            text: text,
            attachmentJSON: attachmentJSON,
            callJSON: nil,
            direction: "out",
            state: MessageDeliveryState.sending.rawValue,
            receivedAt: Date().timeIntervalSince1970
        )
        store.commitOutgoing(
            convID: convID, message: message, seq: seq,
            nextChain: chainKey.base64EncodedString(), // store the key we used
            replacingPlaceholder: placeholderID
        )

        // 3. Direct first, relay fallback (PLAN §3 dialer strategy).
        Haptics.messageSent()
        let via = await sendDirect(envelope, contact: contact)
        if let endpoint = via {
            store.markMessageState(messageID: message.id, state: .sent)
            store.recordLastGood(routingID: contact.routingID, endpoint: endpoint)
            reachability[contact.routingID] = .direct(endpoint.kind)
            store.clearOutbox(messageID: message.id)
        } else {
            reachability[contact.routingID] = .relayed
            await sendViaRelay(envelope, messageID: message.id, contact: contact)
        }
    }

    /// Dial, handshake, send; keep the session alive for the receive loop.
    /// Returns the endpoint that worked, or nil.
    private func sendDirect(_ envelope: Envelope, contact: Contact) async -> Endpoint? {
        guard let peerBundle = contact.identity, let fp = peerBundle.fingerprint else {
            print("meshage-send: no peer fingerprint for \(contact.alias)")
            return nil
        }
        let candidates = DialerPlan.candidates(
            contactEndpoints: contact.endpoints,
            lastGood: contact.lastGood
        )
        guard !candidates.isEmpty else {
            print("meshage-send: no candidate endpoints for \(contact.alias)")
            return nil
        }

        let plan = DialerPlan(
            firstTimeout: .seconds(3),
            raceTimeout: .seconds(8)
        )

        do {
            let (transport, outcomes) = try await plan.dial(
                connector: connector,
                pinnedFingerprint: fp,
                candidates: candidates
            )
            let workingEndpoint = outcomes.compactMap { outcome -> Endpoint? in
                if case let .connected(endpoint) = outcome.result { return endpoint }
                return nil
            }.first

            let peer = PeerSession(transport: transport, expectedFingerprint: fp)
            _ = try await peer.handshakeDialer(myBundle: identity.bundle, keystore: identity.keystore)
            print("meshage-send: direct handshake ok via \(workingEndpoint?.displayString ?? "?")")

            registerDirectSession(routingID: contact.routingID, transport: transport)

            try await transport.send(envelope)
            print("meshage-send: envelope \(envelope.id) sent directly, waiting for ack")
            await awaitDirectAck(envelope.id)
            if let workingEndpoint { lastGood[contact.routingID] = workingEndpoint }
            return workingEndpoint
        } catch {
            print("meshage-send: direct path failed: \(error)")
            return nil
        }
    }

    private func awaitDirectAck(_ envelopeID: String) async {
        // The receive loop flips message state on ack; wait briefly for it.
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let state = (try? await store.database.dbWriter.read { db in
                try Message.fetchOne(db, key: envelopeID)?.state
            }) ?? nil
            if state == MessageDeliveryState.sent.rawValue { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    private func sendViaRelay(_ envelope: Envelope, messageID: String, contact: Contact) async {
        guard let relay = relayClient else {
            print("meshage-send: no relay client configured")
            store.markMessageState(messageID: messageID, state: .failed)
            Haptics.error()
            return
        }
        if relayState != .connected {
            relay.connect()
            for _ in 0..<20 {
                if relayState == .connected { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        do {
            print("meshage-send: routing \(envelope.id) via relay")
            try await relay.route(envelope)
            store.markMessageState(messageID: messageID, state: .sent)
            store.clearOutbox(messageID: messageID)
        } catch {
            print("meshage-send: relay fallback failed: \(error)")
            store.markMessageState(messageID: messageID, state: .failed)
            Haptics.error()
        }
    }

    // MARK: Direct sessions

    private func registerDirectSession(routingID: String, transport: any PeerTransport) {
        if let old = directSessions[routingID] {
            old.receiveLoop.cancel()
        }
        let loop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let envelope = try await transport.receive()
                    let selfStrong = self
                    await MainActor.run {
                        Task { await selfStrong?.handleIncoming(envelope, via: .direct(routingID)) }
                    }
                } catch {
                    await MainActor.run {
                        self?.directSessions[routingID] = nil
                        self?.reachability[routingID] = .offline
                    }
                    return
                }
            }
        }
        directSessions[routingID] = DirectSession(routingID: routingID, transport: transport, receiveLoop: loop)
        reachability[routingID] = .direct(.lan)
    }

    // MARK: Receive

    enum IncomingVia {
        case direct(String)
        case relay
    }

    func handleIncoming(_ envelope: Envelope, via: IncomingVia) async {
        // 1. Signature — unsigned or broken envelopes never reach storage.
        guard envelope.verifySignature(), let senderBundle = envelope.senderBundle,
              let senderFp = senderBundle.fingerprint else { return }
        let senderRoutingID = senderFp.hexString

        // 2. Block list (App Store 1.2 scope, PLAN §9): blocked senders are
        //    silently dropped — no ack, no storage, no error surface.
        guard let contact = store.contact(routingID: senderRoutingID), !contact.isBlocked else { return }

        switch envelope.type {
        case .msg, .endpoints:
            await handleContentEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID, contact: contact, via: via)
        case .call:
            await handleCallEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
        case .ack:
            store.markMessageState(messageID: envelope.id, state: .sent)
        case .receipt:
            handleReceipt(envelope)
        case .typing:
            showTyping(senderRoutingID)
        case .chunk:
            handleChunk(envelope)
        default:
            break
        }
    }

    // MARK: Call signaling (M6)

    /// Decrypt a `.call` envelope and hand it to the call service. Signaling
    /// has no seq, no ratchet position and no DB row — the call service owns
    /// all call state, including the call log written once, at call end.
    private func handleCallEnvelope(_ envelope: Envelope, senderBundle: IdentityPublicBundle, senderRoutingID: String) async {
        guard let body = envelope.body else { return }
        guard let signal = try? identity.keystore.openCallSignal(body) else {
            print("meshage-call: undecryptable call signal from \(senderRoutingID.prefix(8)) — dropped")
            return
        }
        await calls?.handleIncomingSignal(signal, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
    }

    /// Deliver one call-signaling envelope: direct-first (reusing the message
    /// dialer, which keeps the live session registered for follow-up signals),
    /// relay fallback. No ack wait, no outbox, no message-row state — call
    /// signals are ephemeral (M6).
    func deliverCallEnvelope(_ envelope: Envelope, contact: Contact) async {
        if await sendDirect(envelope, contact: contact) != nil { return }
        guard let relay = relayClient else {
            print("meshage-call: no relay client — signal undelivered")
            return
        }
        if relayState != .connected {
            relay.connect()
            for _ in 0..<20 {
                if relayState == .connected { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        do {
            try await relay.route(envelope)
        } catch {
            print("meshage-call: relay signal delivery failed: \(error)")
        }
    }

    private func handleContentEnvelope(
        _ envelope: Envelope,
        senderBundle: IdentityPublicBundle,
        senderRoutingID: String,
        contact: Contact,
        via: IncomingVia
    ) async {
        guard let conv = store.conversation(peerRoutingID: senderRoutingID) else { return }

        // 3. Dedupe (id) + ordering (seq watermark, PLAN §5/§9).
        let exists = (try? await store.database.dbWriter.read { db in
            try Message.filter(sql: "id = ?", arguments: [envelope.id]).fetchCount(db) > 0
        }) ?? false
        guard !exists else { return }
        let incomingSeq = envelope.seq ?? (conv.recvSeqWatermark + 1)
        guard incomingSeq > conv.recvSeqWatermark else { return } // duplicate/old

        // 4. Decrypt. Message bodies ride the per-direction hash ratchet
        //    (context = sender routing ID); endpoint updates use a separate
        //    static context so they never consume ratchet positions.
        guard let body = envelope.body else { return }
        let isEndpointUpdate = envelope.type == .endpoints
        let session = try? identity.session(
            with: senderBundle,
            context: isEndpointUpdate ? "endpoints/\(senderRoutingID)" : senderRoutingID
        )
        guard let session else { return }

        var chain: Data
        if isEndpointUpdate {
            chain = session.initialChainKey
        } else {
            // Stored recvChain = key of the last received message from this peer.
            let last = conv.recvChain.flatMap { Data(base64Encoded: $0) }
            chain = last.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
            for _ in 0..<max(0, incomingSeq - conv.recvSeqWatermark - 1) {
                chain = PairwiseSession.nextChainKey(chain)
            }
        }
        guard let payload = try? session.openPayload(body, chainKey: chain) else {
            return // undecryptable = not for us / tampered — drop
        }

        let now = Date().timeIntervalSince1970
        let message = Message(
            id: envelope.id,
            conv: conv.id,
            senderRoutingID: senderRoutingID,
            seq: incomingSeq,
            ts: Double(envelope.ts ?? Int(now * 1000)),
            kind: payload.kind == .text ? .text : (payload.kind == .attachmentMeta ? .attachment : .endpointUpdate),
            text: payload.text,
            attachmentJSON: payload.attachment.flatMap {
                (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) }
            },
            callJSON: nil,
            direction: "in",
            state: "delivered",
            receivedAt: now
        )

        _ = try? await store.database.dbWriter.write { db in
            guard var updated = try Conversation.fetchOne(db, key: conv.id) else { return }
            if !isEndpointUpdate {
                // Endpoint updates ride outside the ratchet — no chain/watermark move.
                updated.recvSeqWatermark = incomingSeq
                updated.recvChain = chain.base64EncodedString()
            }
            updated.lastMessageAt = now
            if payload.kind == .text { updated.unreadCount += 1 }
            try updated.save(db)
            var savedMessage = message
            try savedMessage.save(db)
        }

        // 5. Transport-level ack on direct links (relay acks the inbox item).
        if case .direct = via, let transport = directSessions[senderRoutingID]?.transport {
            try? await transport.send(Envelope(type: .ack, id: envelope.id))
        }

        // 6. Endpoint updates refresh reachability hints (PLAN §3).
        if let endpoints = payload.endpoints {
            store.updateEndpoints(routingID: senderRoutingID, endpoints: endpoints, replace: false)
        }
    }

    private func handleReceipt(_ envelope: Envelope) {
        // Direct-only; over relay, receipts ride sealed .msg bodies (PLAN §5).
        guard let body = envelope.body,
              let payload = try? JSONDecoder().decode(ReceiptPayload.self, from: body) else { return }
        let state: MessageDeliveryState = payload.state == .read ? .read : .delivered
        store.markMessageState(messageID: payload.messageID, state: state)
    }

    private func handleChunk(_ envelope: Envelope) {
        guard let body = envelope.body,
              let chunk = try? JSONDecoder().decode(BlobChunk.self, from: body) else { return }
        ChunkRegistry.shared.add(chunk)
    }

    private func showTyping(_ routingID: String) {
        typingFrom.insert(routingID)
        typingTimers[routingID]?.cancel()
        typingTimers[routingID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            await MainActor.run { self?.typingFrom.remove(routingID) }
        }
    }

    // MARK: Receipts & presence

    /// Send read receipts for a conversation's incoming messages (direct only —
    /// relays never learn read state, PLAN §5).
    func markConversationRead(convID: String) {
        store.markRead(convID: convID)
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity,
              let transport = directSessions[conv.peerRoutingID]?.transport else { return }
        _ = peerBundle

        let receipts = (store.messagesByConv[convID] ?? []).filter { !$0.isOutgoing && $0.state == "delivered" }
        for message in receipts {
            let payload = ReceiptPayload(messageID: message.id, state: .read)
            var env = Envelope(
                type: .receipt,
                to: peerBundle.base64,
                conv: convID,
                sender: identity.bundle.base64,
                body: try? JSONEncoder().encode(payload)
            )
            try? env.sign(with: identity.keystore)
            Task { try? await transport.send(env) }
        }
    }

    func setTyping(convID: String) {
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity,
              let transport = directSessions[conv.peerRoutingID]?.transport else { return }
        var env = Envelope(
            type: .typing,
            to: peerBundle.base64,
            conv: convID,
            sender: identity.bundle.base64
        )
        try? env.sign(with: identity.keystore)
        Task { try? await transport.send(env) }
    }

    /// Publish fresh endpoints via the relay inbox (endpoint churn, PLAN §3).
    /// Endpoint envelopes use the dedicated static context — they carry no seq
    /// and must never consume message-ratchet positions.
    func publishEndpoints(_ endpoints: [Endpoint]) async {
        guard let relay = relayClient, relayState == .connected else { return }
        for contact in store.contacts where !contact.isBlocked {
            guard let peerBundle = contact.identity else { continue }
            guard let session = try? identity.session(with: peerBundle, context: "endpoints/\(myRoutingID)") else { continue }
            guard let body = try? session.seal(payload: InnerPayload(endpoints: endpoints), chainKey: session.initialChainKey) else { continue }
            var env = Envelope(
                type: .endpoints,
                to: peerBundle.base64,
                conv: store.conversation(peerRoutingID: contact.routingID)?.id,
                sender: identity.bundle.base64,
                body: body
            )
            try? env.sign(with: identity.keystore)
            try? await relay.route(env)
        }
    }
}

/// Assembles attachment chunks arriving over direct/relay (M5 scope lite).
final class ChunkRegistry: @unchecked Sendable {
    static let shared = ChunkRegistry()
    private var assemblers: [String: BlobAssembler] = [:]
    private let lock = NSLock()

    func add(_ chunk: BlobChunk) {
        lock.lock(); defer { lock.unlock() }
        let assembler = assemblers[chunk.blobID] ?? BlobAssembler(blobID: chunk.blobID, totalChunks: chunk.total)
        try? assembler.add(chunk)
        assemblers[chunk.blobID] = assembler
    }

    func assembled(_ blobID: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return try? assemblers[blobID]?.assemble()
    }
}
