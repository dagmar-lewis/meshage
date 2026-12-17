import MeshCore
import Combine
import CryptoKit
import Foundation
import OSLog
import UIKit

/// A live, authenticated direct session to one contact.
struct DirectSession {
    let routingID: String
    let transport: any PeerTransport
    let receiveLoop: Task<Void, Never>
}

/// The app's messaging orchestrator (PLAN §3–§6, §9; delivery contract
/// PLAN-v5 §4/§6):
///
/// **Send** = seal → sign → persist (message + sealed outbox bytes, one
/// transaction) → direct-first, relay fallback. "Sent" is set by a peer ack on
/// a direct link or by `relayReceived` from the relay — never by the socket
/// write. The outbox drain retries forever (full jitter) and resends identical
/// bytes, which the relay dedupes by envelope id.
///
/// **Receive** = verify → dedupe → seq classify (with a bounded gap stash so
/// late messages still decrypt) → decrypt → persist → **then** ack / receipt.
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
    /// Relay events from the socket pump, consumed serially to keep frame order.
    private var relayEvents: AsyncStream<RelayEvent>.Continuation?
    private var relayEventTask: Task<Void, Never>?

    /// Dial bookkeeping — what worked, per contact (PLAN §3 last-good).
    private var lastGood: [String: Endpoint] = [:]

    // MARK: Outbox state (PLAN-v5 §6.2)

    private var isDraining = false
    private var drainAgain = false
    /// Messages handed to the relay, awaiting relayReceived / deliveryError.
    private var inFlight: Set<String> = []
    /// Chain keys for skipped seq positions per conversation, so a late
    /// message inside a short gap still decrypts (hash ratchet is
    /// forward-only, PLAN-v5 §6.3). Bounded per conversation.
    private var pendingChains: [String: [Int: Data]] = [:]
    private let maxStashedChains = 64

    private var myRoutingID: String { identity.routingID }

    init(store: ChatStore, identity: IdentityManager) {
        self.store = store
        self.identity = identity
        self.blob = BlobService(store: store, identity: identity)
    }

    deinit {
        relayEvents?.finish()
        relayEventTask?.cancel()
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
        // Decision D3: bake in the default relay for fresh installs (a user
        // edit always wins — the default is applied once, by writing it).
        if store.setting("relay.url") == nil, let fallback = RelayDefaults.defaultURL {
            store.setSetting("relay.url", fallback)
        }
        guard let urlString = store.setting("relay.url"), let url = URL(string: urlString) else { return }
        // The any-URL contract: Settings stores the RelayURL-normalized base
        // plus whether the operator typed a scheme — implicit schemes may fall
        // back to plain http after a TLS failure (PLAN-v5 §3).
        let schemeImplicit = store.setting("relay.urlImplicit") == "1"
        let client = RelayClient(url: url, schemeImplicit: schemeImplicit, keystore: { [identity] in identity.keystore })
        relayClient = client
        blob.relay = client
        client.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.relayState = state
            }
            .store(in: &subscriptions)
        // Serial event pipe: the socket pump yields, one task consumes in
        // order — envelopes, confirmations and errors are processed in the
        // exact frame order they arrived (PLAN-v5 §6.1).
        let (stream, continuation) = AsyncStream<RelayEvent>.makeStream(bufferingPolicy: .unbounded)
        relayEvents = continuation
        client.onEvent = { [continuation] event in
            continuation.yield(event)
        }
        relayEventTask?.cancel()
        relayEventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.handleRelayEvent(event)
            }
        }
        client.connect()
        Task { try? await client.register() }
    }

    /// Called on foregrounding (`scenePhase == .active`) and on network-path
    /// changes (PLAN-v5 §6.1): validate the cached socket with a ping (never
    /// trust `.connected`), reconnect if needed, then drain + sync.
    func ensureConnected() {
        guard store.setting("relay.url") != nil else { return }
        guard let relay = relayClient else {
            startRelay()
            return
        }
        Task {
            await relay.validateAndReconnect()
            await drainOutbox()
        }
    }

    /// `.background` (PLAN-v5 §6.4): finish in-flight sends/acks inside a
    /// background task, then close the socket cleanly instead of leaving a
    /// half-open connection for the relay to age out.
    func flushForBackground() {
        guard let relay = relayClient, relayState != .idle else { return }
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "meshage-flush")
        Task { @MainActor [weak self] in
            await self?.drainOutbox()
            try? await Task.sleep(for: .milliseconds(800)) // let acks/receipts flush
            relay.disconnect()
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
            }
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

    // MARK: Relay events

    private func handleRelayEvent(_ event: RelayEvent) async {
        switch event {
        case let .envelope(envelope):
            await handleIncoming(envelope, via: .relay)
        case let .received(id):
            // relayReceived = durably queued — this is "sent" (PLAN-v5 §4.1).
            store.markMessageState(messageID: id, state: .sent)
            store.clearOutbox(messageID: id)
            inFlight.remove(id)
        case let .deliveryError(notice):
            handleDeliveryError(notice)
        case let .welcome(welcome):
            // Heartbeat cadence and features are consumed by RelayClient; the
            // server timestamp matters for call staleness (used in P2).
            _ = welcome
        case .connected:
            await drainOutbox()
        }
    }

    /// A relay error tied to one of OUR envelopes (`ref`): retryable codes go
    /// back to the outbox with the advised delay; anything else is a hard
    /// failure the user can tap to retry (PLAN-v5 §6.2).
    private func handleDeliveryError(_ notice: RelayErrorNotice) {
        guard let ref = notice.ref else { return } // connection-level — the client handles those
        if notice.isRetryable {
            let delay = Double(notice.retryAfterMs ?? 30_000) / 1000.0
            store.updateOutbox(
                messageID: ref,
                attempts: retryAttempts(messageID: ref),
                nextRetryAt: Date().timeIntervalSince1970 + delay,
                error: notice.detail ?? notice.code
            )
            inFlight.remove(ref)
        } else {
            store.markMessageState(messageID: ref, state: .failed)
            store.clearOutbox(messageID: ref)
            inFlight.remove(ref)
            Haptics.error()
        }
    }

    private func retryAttempts(messageID: String) -> Int {
        store.pendingOutbox().first(where: { $0.messageID == messageID })?.attempts ?? 0
    }

    /// Tap-to-retry on a failed bubble (PLAN-v5 §6.2): forget the backoff and
    /// drain immediately — the sealed envelope bytes are still in the outbox.
    func retryFailed(messageID: String) {
        store.updateOutbox(messageID: messageID, attempts: 0, nextRetryAt: 0, error: nil)
        Task { await drainOutbox() }
    }

    /// Full-jitter capped exponential (AWS study; PLAN-v5 §6.1), 1 s–60 s.
    private func retryDelay(attempts: Int) -> Double {
        let exponential = min(60.0, pow(2.0, Double(min(max(attempts, 1), 6))))
        return Double.random(in: 1..<exponential)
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
        let envelopeBytes = try? envelope.encoded()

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
        // 3. Persist message + sealed outbox bytes in ONE transaction — a
        //    retry can now resend identical bytes even after a crash
        //    (PLAN-v5 §6.2).
        store.commitOutgoing(
            convID: convID, message: message, seq: seq,
            nextChain: chainKey.base64EncodedString(), // store the key we used
            replacingPlaceholder: placeholderID,
            envelopeData: envelopeBytes
        )

        // 4. Direct first, relay fallback (PLAN §3 dialer strategy).
        Haptics.messageSent()
        let via = await sendDirect(envelope, contact: contact, waitAck: true)
        if let endpoint = via {
            store.markMessageState(messageID: message.id, state: .sent)
            store.recordLastGood(routingID: contact.routingID, endpoint: endpoint)
            reachability[contact.routingID] = .direct(endpoint.kind)
            store.clearOutbox(messageID: message.id)
        } else {
            reachability[contact.routingID] = .relayed
            await sendViaRelay(envelope)
        }
    }

    /// Dial, handshake, send; keep the session alive for the receive loop.
    /// Returns the endpoint that worked, or nil. `waitAck: false` for control
    /// traffic (call signals, receipts) that has no direct-ack semantics —
    /// waiting 8 s on a confirmation that can never arrive delayed every
    /// hang-up by 8 s (PLAN-v5 root cause C2).
    private func sendDirect(_ envelope: Envelope, contact: Contact, waitAck: Bool) async -> Endpoint? {
        guard let peerBundle = contact.identity, let fp = peerBundle.fingerprint else {
            Logger(subsystem: "app.meshage", category: "send")
                .debug("no peer fingerprint for \(contact.alias, privacy: .public)")
            return nil
        }
        let candidates = DialerPlan.candidates(
            contactEndpoints: contact.endpoints,
            lastGood: contact.lastGood
        )
        guard !candidates.isEmpty else { return nil }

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

            registerDirectSession(routingID: contact.routingID, transport: transport)

            try await transport.send(envelope)
            if waitAck {
                await awaitDirectAck(envelope.id)
            }
            if let workingEndpoint { lastGood[contact.routingID] = workingEndpoint }
            return workingEndpoint
        } catch {
            Logger(subsystem: "app.meshage", category: "send")
                .debug("direct path failed: \(String(describing: error), privacy: .public)")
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

    /// Hand the sealed envelope to the relay. Confirmation arrives later as
    /// `relayReceived`; the message STAYS in the outbox until then, so a lost
    /// frame or a dead relay is retried, never silently "sent" (PLAN-v5 §4.1).
    private func sendViaRelay(_ envelope: Envelope) async {
        guard let relay = relayClient else {
            Logger(subsystem: "app.meshage", category: "send")
                .info("no relay configured — message queued in the outbox")
            return
        }
        guard relayState == .connected else {
            relay.connect() // .connected event drains the outbox
            return
        }
        do {
            try await relay.route(envelope)
            inFlight.insert(envelope.id)
        } catch {
            // Transient write failure: schedule an outbox retry.
            store.updateOutbox(
                messageID: envelope.id,
                attempts: 1,
                nextRetryAt: Date().timeIntervalSince1970 + retryDelay(attempts: 1),
                error: error.localizedDescription
            )
        }
    }

    // MARK: Outbox drain (PLAN-v5 §6.2)

    /// Retry everything queued. Triggered by send, relay connect, foreground.
    /// Sends per conversation in seq order (outbox is nextRetryAt-ordered);
    /// relay-first for backlog, direct fast-path when a dial succeeds.
    func drainOutbox() async {
        guard !isDraining else {
            drainAgain = true
            return
        }
        isDraining = true
        defer {
            isDraining = false
            if drainAgain {
                drainAgain = false
                Task { await self.drainOutbox() }
            }
        }
        let items = store.pendingOutbox(now: Date().timeIntervalSince1970)
        for item in items {
            guard !inFlight.contains(item.messageID) else { continue }
            guard let data = item.envelopeData, let envelope = try? Envelope.decode(data) else {
                // Pre-v5 row without sealed bytes — not resendable.
                store.clearOutbox(messageID: item.messageID)
                continue
            }
            guard let conv = store.conversation(id: item.conv),
                  let contact = store.contact(routingID: conv.peerRoutingID),
                  !contact.isBlocked else {
                store.clearOutbox(messageID: item.messageID)
                continue
            }

            inFlight.insert(item.messageID)
            let via = await sendDirect(envelope, contact: contact, waitAck: true)
            if let endpoint = via {
                store.markMessageState(messageID: item.messageID, state: .sent)
                store.recordLastGood(routingID: contact.routingID, endpoint: endpoint)
                reachability[contact.routingID] = .direct(endpoint.kind)
                store.clearOutbox(messageID: item.messageID)
                inFlight.remove(item.messageID)
                continue
            }

            guard relayState == .connected, let relay = relayClient else {
                inFlight.remove(item.messageID)
                break // wait for the .connected event instead of churning
            }
            do {
                try await relay.route(envelope)
                // Stays in outbox + inFlight until relayReceived / error.
            } catch {
                inFlight.remove(item.messageID)
                let attempts = item.attempts + 1
                store.updateOutbox(
                    messageID: item.messageID,
                    attempts: attempts,
                    nextRetryAt: Date().timeIntervalSince1970 + retryDelay(attempts: attempts),
                    error: error.localizedDescription
                )
                break // relay write failed — back off, don't hammer
            }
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
            let handled = await handleContentEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID, contact: contact, via: via)
            // 3. Ack only after the local commit decision is made — an
            //    unacked envelope is redelivered by the next fetch, a
            //    prematurely acked one is gone forever (PLAN-v5 §4.2/R8).
            if handled {
                switch via {
                case .relay:
                    try? await relayClient?.sendRelayAck([envelope.id])
                case let .direct(routingID):
                    if let transport = directSessions[routingID]?.transport {
                        try? await transport.send(Envelope(type: .ack, id: envelope.id))
                    }
                }
            }
        case .call:
            await handleCallEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
        case .ack:
            store.markMessageState(messageID: envelope.id, state: .sent)
        case .receipt:
            await handleReceiptEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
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
            Logger(subsystem: "app.meshage", category: "call")
                .info("undecryptable call signal from \(senderRoutingID.prefix(8), privacy: .public) — dropped")
            return
        }
        await calls?.handleIncomingSignal(signal, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
    }

    /// Deliver one call-signaling envelope: the hot relay socket FIRST —
    /// signaling is latency-sensitive and the old direct-first dial (3 s +
    /// 8 s timeouts) delayed every offer and hang-up by up to 11 s when peers
    /// were apart (PLAN-v5 root cause C1). An already-open direct session is
    /// used opportunistically. No ack wait; the relay confirms like any
    /// envelope, and call signals have no outbox row (ephemeral, M6).
    func deliverCallEnvelope(_ envelope: Envelope, contact: Contact) async {
        if directSessions[contact.routingID] != nil,
           await sendDirect(envelope, contact: contact, waitAck: false) != nil {
            return
        }
        guard let relay = relayClient else {
            Logger(subsystem: "app.meshage", category: "call")
                .info("no relay client — signal undelivered")
            return
        }
        if relayState != .connected {
            relay.connect()
            for _ in 0..<12 {
                if relayState == .connected { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        do {
            try await relay.route(envelope)
        } catch {
            Logger(subsystem: "app.meshage", category: "call")
                .error("relay signal delivery failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Content envelopes (ordering + gaps)

    /// Handle one msg/endpoints envelope. Returns true when the envelope was
    /// consumed (persisted, duplicate, or replay) — i.e. safe to ack; false
    /// when it must be redelivered (undecryptable: key state may catch up).
    private func handleContentEnvelope(
        _ envelope: Envelope,
        senderBundle: IdentityPublicBundle,
        senderRoutingID: String,
        contact: Contact,
        via: IncomingVia
    ) async -> Bool {
        guard let conv = store.conversation(peerRoutingID: senderRoutingID) else { return true }

        // Dedupe (id) — relays may redeliver.
        let exists = (try? await store.database.dbWriter.read { db in
            try Message.filter(sql: "id = ?", arguments: [envelope.id]).fetchCount(db) > 0
        }) ?? false
        guard !exists else { return true }
        let incomingSeq = envelope.seq ?? (conv.recvSeqWatermark + 1)

        // 4. Decrypt. Message bodies ride the per-direction hash ratchet
        //    (context = sender routing ID); endpoint updates use a separate
        //    static context so they never consume ratchet positions.
        guard let body = envelope.body else { return true }
        let isEndpointUpdate = envelope.type == .endpoints
        let session = try? identity.session(
            with: senderBundle,
            context: isEndpointUpdate ? "endpoints/\(senderRoutingID)" : senderRoutingID
        )
        guard let session else { return true }

        var chain: Data
        var advanceWatermark: Bool
        let baseChain = conv.recvChain.flatMap { Data(base64Encoded: $0) }.map(PairwiseSession.nextChainKey)
            ?? session.initialChainKey

        if isEndpointUpdate {
            chain = session.initialChainKey
            advanceWatermark = false
        } else if incomingSeq <= conv.recvSeqWatermark {
            // Late arrival for a gap we skipped: the hash ratchet cannot run
            // backward, but the skipped positions' chains were stashed when
            // the gap was crossed (PLAN-v5 §6.3). No stash → duplicate/replay.
            guard let stashed = pendingChains[conv.id]?.removeValue(forKey: incomingSeq) else {
                return true
            }
            chain = stashed
            advanceWatermark = false
        } else if incomingSeq > conv.recvSeqWatermark + 1 {
            // Gap: decrypt this message now (ratchet derives forward), stash
            // the skipped positions' chains for late arrivals, and do NOT
            // advance the watermark — the old code jumped it here, which
            // permanently rejected the missing message when it arrived late
            // (PLAN-v5 root cause R10).
            chain = baseChain
            for _ in 0..<(incomingSeq - conv.recvSeqWatermark - 1) {
                chain = PairwiseSession.nextChainKey(chain)
            }
            stashGapChains(convID: conv.id, base: baseChain, from: conv.recvSeqWatermark + 1, upto: incomingSeq)
            advanceWatermark = false
        } else {
            // Contiguous: advance the watermark + recv chain.
            chain = baseChain
            advanceWatermark = true
        }

        guard let payload = try? session.openPayload(body, chainKey: chain) else {
            return false // undecryptable = not for us / tampered / key race — keep queued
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

        let advance = advanceWatermark
        let chainForSave = chain
        _ = try? await store.database.dbWriter.write { db in
            guard var updated = try Conversation.fetchOne(db, key: conv.id) else { return }
            // Advance the watermark only when contiguous — a late gap message
            // must never move it backward (or forward past a still-missing
            // position, which the old code did, PLAN-v5 R10).
            if advance && !isEndpointUpdate {
                updated.recvSeqWatermark = incomingSeq
                updated.recvChain = chainForSave.base64EncodedString()
            }
            updated.lastMessageAt = now
            if payload.kind == .text { updated.unreadCount += 1 }
            try updated.save(db)
            var savedMessage = message
            try savedMessage.save(db)
        }

        // Delivered receipt (sealed, direct or relay — PLAN-v5 §6.3). Content
        // only; endpoint updates and gap replays don't receipt.
        if !isEndpointUpdate, payload.kind == .text || payload.kind == .attachmentMeta {
            Task { await sendReceipt(to: contact, peerBundle: senderBundle, convID: conv.id, messageID: envelope.id, read: false) }
        }

        // 5. Endpoint updates refresh reachability hints (PLAN §3).
        if let endpoints = payload.endpoints {
            store.updateEndpoints(routingID: senderRoutingID, endpoints: endpoints, replace: false)
        }
        return true
    }

    /// Stash chain keys for `from..<upto` (bounded per conversation) so late
    /// messages inside the gap decrypt when they eventually arrive.
    private func stashGapChains(convID: String, base: Data, from: Int, upto: Int) {
        var stash = pendingChains[convID] ?? [:]
        var chain = base
        for seq in from..<upto {
            stash[seq] = chain
            chain = PairwiseSession.nextChainKey(chain)
        }
        if stash.count > maxStashedChains {
            // Keep the highest seqs — the nearest to the watermark are the
            // most likely to arrive late.
            let keep = Set(stash.keys.sorted(by: >).prefix(maxStashedChains))
            stash = stash.filter { keep.contains($0.key) }
        }
        pendingChains[convID] = stash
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

    // MARK: Receipts (PLAN-v5 §6.3)

    /// Sealed receipt: `.receipt` envelope type, static `receipts/<sender>`
    /// context (no seq — never touches the message ratchet), delivered
    /// direct-first or via the relay. Old relays reject routed receipts with
    /// an error frame; that is an accepted degradation, not a message failure.
    private func sendReceipt(to contact: Contact, peerBundle: IdentityPublicBundle, convID: String?, messageID: String, read: Bool) async {
        guard let session = try? identity.session(with: peerBundle, context: "receipts/\(myRoutingID)") else { return }
        let payload = InnerPayload(receipt: ReceiptPayload(messageID: messageID, state: read ? .read : .delivered))
        guard let body = try? session.seal(payload: payload, chainKey: session.initialChainKey) else { return }
        var env = Envelope(
            type: .receipt,
            to: peerBundle.base64,
            conv: convID,
            sender: identity.bundle.base64,
            body: body
        )
        try? env.sign(with: identity.keystore)
        if await sendDirect(env, contact: contact, waitAck: false) != nil { return }
        try? await relayClient?.route(env)
    }

    /// Incoming `.receipt`: v5 sealed form first, legacy unsealed direct form
    /// second (older peers).
    private func handleReceiptEnvelope(_ envelope: Envelope, senderBundle: IdentityPublicBundle, senderRoutingID: String) async {
        if let body = envelope.body,
           let session = try? identity.session(with: senderBundle, context: "receipts/\(senderRoutingID)"),
           let payload = try? session.openPayload(body, chainKey: session.initialChainKey),
           let receipt = payload.receipt {
            store.markMessageState(messageID: receipt.messageID, state: receipt.state == .read ? .read : .delivered)
            return
        }
        handleReceipt(envelope)
    }

    /// Legacy direct-transport receipt (unsealed JSON body).
    private func handleReceipt(_ envelope: Envelope) {
        guard let body = envelope.body,
              let payload = try? JSONDecoder().decode(ReceiptPayload.self, from: body) else { return }
        let state: MessageDeliveryState = payload.state == .read ? .read : .delivered
        store.markMessageState(messageID: payload.messageID, state: state)
    }

    /// Mark a conversation read and send read receipts for every delivered
    /// incoming message — over an open direct link, otherwise sealed via the
    /// relay (relays see only opaque receipts, PLAN-v5 §6.3).
    func markConversationRead(convID: String) {
        store.markRead(convID: convID)
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity else { return }

        let receipts = (store.messagesByConv[convID] ?? []).filter { !$0.isOutgoing && $0.state == MessageDeliveryState.delivered.rawValue }
        for message in receipts {
            Task {
                await sendReceipt(to: contact, peerBundle: peerBundle, convID: convID, messageID: message.id, read: true)
            }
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
