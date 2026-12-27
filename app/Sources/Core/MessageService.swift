import MeshCore
import Combine
import CryptoKit
import Foundation
import OSLog
import UIKit

/// Settings keys that gate behaviour (values are strings; absent = default).
enum SettingKey {
    static let relayURL = "relay.url"
    static let relayURLImplicit = "relay.urlImplicit"
    /// "0" disables read receipts (delivered receipts still go out).
    static let readReceipts = "receipts.read"
    /// "0" stops attaching sealed notification previews to outgoing mail.
    static let pushPreviews = "push.previews"
    /// Photo/video quality before sending (`MediaQuality` raw value; absent = balanced).
    static let mediaQuality = "media.quality"
    /// Selected theme (`AppThemeID` raw value; absent = ledger).
    static let appTheme = "appearance.theme"
    /// Chat background mode (`ChatBackgroundKind` raw value; absent = pattern).
    static let chatBackgroundKind = "appearance.background"
    /// Photo background blur radius (points; default 10).
    static let chatBackgroundBlur = "appearance.backgroundBlur"
    /// Photo background dim overlay opacity (0...0.85; default 0.35).
    static let chatBackgroundDim = "appearance.backgroundDim"
    /// "1" requires Face ID / device passcode to open the app.
    static let appLock = "privacy.appLock"
    /// JSON array of backup relay base URLs (failover list, primary first).
    static let relayBackups = "relay.backups"
}

/// A live, authenticated direct session to one contact.
struct DirectSession {
    let routingID: String
    let transport: any PeerTransport
    let receiveLoop: Task<Void, Never>
}

/// How a direct send ended.
private struct DirectOutcome {
    /// The envelope was written to a live direct link.
    var connected: Bool
    /// The peer acked it over that link within the deadline.
    var acked: Bool
    /// The endpoint that answered (nil when an existing session was reused).
    var endpoint: Endpoint?
}

/// One sealed envelope queued for a contact, ready to dispatch.
private struct QueuedEnvelope {
    var envelope: Envelope
    var contact: Contact
    /// The send-chain key the body was sealed with (stored on commit).
    var chainKey: Data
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
/// **Receive** = verify → dedupe → seq classify (with a persisted gap stash so
/// late messages still decrypt) → decrypt → persist → **then** ack / receipt.
/// Anything this device will never be able to read is acked too, after
/// bounded retries, so the relay stops redelivering it on every reconnect.
@MainActor
final class MessageService: ObservableObject {
    /// Builds the client for one relay. Tests substitute one whose wire is an
    /// in-memory bridge to a real `RelayCore` hub.
    typealias RelayClientFactory = @MainActor (
        _ url: URL,
        _ schemeImplicit: Bool,
        _ keystore: @escaping @MainActor () -> any IdentityKeystore
    ) -> RelayClient

    let store: ChatStore
    let identity: any IdentityProviding
    /// Call-signaling sink (M6) — set by the composition root at startup.
    /// `weak` because AppEnvironment owns both services.
    weak var calls: CallService?

    @Published private(set) var relayState: RelayConnectionState = .idle
    @Published private(set) var reachability: [String: ReachabilityState] = [:]
    @Published private(set) var typingFrom: Set<String> = []

    /// Our inbox relay — the device is registered on it and listens to it.
    /// Call signaling and push tokens go through this one.
    private(set) var relayClient: RelayClient?
    let blob: BlobService
    private var directSessions: [String: DirectSession] = [:]
    private var listener: DirectListener?
    private let connector: any EndpointConnector
    private var subscriptions = Set<AnyCancellable>()
    private var relaySubscriptions: [String: AnyCancellable] = [:]
    private var typingTimers: [String: Task<Void, Never>] = [:]
    /// Relay events from every client's socket pump, consumed serially to keep
    /// frame order.
    private var relayEvents: AsyncStream<RelayEvent>.Continuation?
    private var relayEventTask: Task<Void, Never>?

    /// Every relay this device talks to, keyed by canonical base URL: ours,
    /// plus one for each distinct relay named on a contact's card. A contact
    /// on another relay is reached through THEIR relay — that is where their
    /// inbox lives (cross-relay routing, PLAN-v5 §3).
    private var relayClients: [String: RelayClient] = [:]
    private var homeRelayURL: String?
    private let relayFactory: RelayClientFactory
    private let startsDirectListener: Bool

    /// Dial bookkeeping — what worked, per contact (PLAN §3 last-good).
    private var lastGood: [String: Endpoint] = [:]

    // MARK: Outbox state (PLAN-v5 §6.2)

    private var isDraining = false
    private var drainAgain = false
    /// Envelopes handed to a relay, awaiting relayReceived / deliveryError.
    private var inFlight: Set<String> = []
    /// Chain keys for skipped seq positions per conversation, so a late
    /// message inside a short gap still decrypts (hash ratchet is
    /// forward-only, PLAN-v5 §6.3). Backed by the `gap_chain` table so the
    /// stash survives a relaunch; bounded per conversation.
    private var pendingChains: [String: [Int: Data]] = [:]
    /// Seqs received beyond the watermark this launch, so a position is never
    /// re-stashed after it arrived (that would pin the watermark below it).
    private var receivedSeqs: [String: Set<Int>] = [:]
    private let maxStashedChains = 64
    /// Decrypt attempts per envelope id — a message that stays unreadable
    /// after `maxDecryptAttempts` is recorded as a gap and acked.
    private var decryptAttempts: [String: Int] = [:]
    static let maxDecryptAttempts = 5
    /// Delay before each decrypt retry re-fetches (lets an identity handoff
    /// or other missing key state arrive).
    static let decryptRetryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(60)]
    /// Instance copy so tests can shorten the schedule.
    var decryptRetrySchedule = MessageService.decryptRetryDelays
    private var retryFetchTasks: [String: Task<Void, Never>] = [:]

    /// Direct-link ack waiters (envelope id → continuation) and the ids that
    /// were acked while waiting.
    private var directAckWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var directAcked: Set<String> = []
    static let directAckTimeout: Duration = .seconds(8)
    var directAckTimeout = MessageService.directAckTimeout

    /// Relay acks are coalesced: one frame per flush instead of one per message.
    private var pendingRelayAcks: [String] = []
    private var ackFlushTask: Task<Void, Never>?
    private static let ackBatchSize = 50

    private var lastTypingSent: [String: Date] = [:]
    /// Last policy frame state sent to the home relay (skip redundant frames).
    private var lastSyncedAllow: [String]?
    private var lastSyncedMuted: [String]?
    /// Live-only typing frames are rate-limited per identity on the relay.
    private static let typingThrottle: TimeInterval = 2.5

    private var myRoutingID: String { identity.routingID }

    /// Relay-time "now" in ms: the local clock corrected by the home relay's
    /// offset, so timestamps agree across devices with skewed clocks.
    var nowMs: Int {
        Int(Date().timeIntervalSince1970 * 1000) + Int(relayClient?.serverTimeOffsetMs ?? 0)
    }

    init(
        store: ChatStore,
        identity: any IdentityProviding,
        startsDirectListener: Bool = true,
        connector: any EndpointConnector = WSDialer(),
        relayFactory: @escaping RelayClientFactory = { url, schemeImplicit, keystore in
            RelayClient(url: url, schemeImplicit: schemeImplicit, keystore: keystore)
        }
    ) {
        self.store = store
        self.identity = identity
        self.startsDirectListener = startsDirectListener
        self.connector = connector
        self.relayFactory = relayFactory
        self.blob = BlobService(store: store, identity: identity)

        // The Notification Service Extension shows previews only for known
        // contacts: keep its copy of the contact routing ids current.
        store.$contacts
            .receive(on: DispatchQueue.main)
            .sink { [weak self] contacts in
                PreviewKeyStore.setKnownSenders(Set(contacts.map(\.routingID)))
                Task { @MainActor in await self?.syncRelayPolicy() }
            }
            .store(in: &subscriptions)

        // Mute changes sync the relay's alert-push policy (mail still queues).
        store.$conversations
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in await self?.syncRelayPolicy() }
            }
            .store(in: &subscriptions)

        let (stream, continuation) = AsyncStream<RelayEvent>.makeStream(bufferingPolicy: .unbounded)
        relayEvents = continuation
        relayEventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.handleRelayEvent(event)
            }
        }
    }

    deinit {
        relayEvents?.finish()
        relayEventTask?.cancel()
    }

    // MARK: Startup

    func start() {
        startRelay()
        if startsDirectListener { startListener() }
    }

    func startRelay() {
        // Decision D3: bake in the default relay for fresh installs (a user
        // edit always wins — the default is applied once, by writing it).
        if store.setting(SettingKey.relayURL) == nil, let fallback = RelayDefaults.defaultURL {
            store.setSetting(SettingKey.relayURL, fallback)
        }
        guard let urlString = store.setting(SettingKey.relayURL),
              let normalized = RelayURL.normalize(urlString) else { return }
        // The any-URL contract: Settings stores the RelayURL-normalized base
        // plus whether the operator typed a scheme — implicit schemes may fall
        // back to plain http after a TLS failure (PLAN-v5 §3).
        let schemeImplicit = store.setting(SettingKey.relayURLImplicit) == "1"
        homeRelayURL = normalized.baseURL
        relayClient = client(forRelay: normalized.baseURL, schemeImplicit: schemeImplicit)
        blob.relay = relayClient
        // Relay failover list: connect + register on every backup relay too so
        // mail routed there (when a sender's primary is unreachable) is pulled
        // and live-delivered like on the primary.
        for backup in Self.backupRelayURLs(store: store) where backup != normalized.baseURL {
            _ = client(forRelay: backup, schemeImplicit: false)
        }
    }

    /// Backup relay base URLs from settings (normalized, de-duplicated).
    static func backupRelayURLs(store: ChatStore) -> [String] {
        guard let raw = store.setting(SettingKey.relayBackups),
              let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        var seen = Set<String>()
        var out: [String] = []
        for entry in list {
            guard let normalized = RelayURL.normalize(entry)?.baseURL, seen.insert(normalized).inserted else { continue }
            out.append(normalized)
        }
        return out
    }

    /// The relay URL changed (Settings): drop every client, reconnect.
    func restartRelay() {
        stopRelay()
        startRelay()
    }

    func stopRelay() {
        lastSyncedAllow = nil
        lastSyncedMuted = nil
        for client in relayClients.values { client.disconnect() }
        relayClients.removeAll()
        relaySubscriptions.removeAll()
        homeRelayURL = nil
        relayClient = nil
        blob.relay = nil
        relayState = .idle
    }

    /// Get (or lazily create and connect) the client for one relay.
    private func client(forRelay baseURL: String, schemeImplicit: Bool) -> RelayClient? {
        if let existing = relayClients[baseURL] {
            existing.connect()
            return existing
        }
        guard let url = URL(string: baseURL) else { return nil }
        let client = relayFactory(url, schemeImplicit, { [identity] in identity.keystore })
        relayClients[baseURL] = client
        relaySubscriptions[baseURL] = client.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                if self.homeRelayURL == baseURL { self.relayState = state }
            }
        client.onEvent = { [weak self] event in
            self?.relayEvents?.yield(event)
        }
        client.connect()
        Task { try? await client.register() }
        return client
    }

    /// Base URLs of every relay this device currently has a live connection to
    /// (home + backups + lazily created contact relays). Observability/tests.
    var connectedRelayBaseURLs: [String] {
        relayClients.values.filter { $0.state == .connected }.map(\.baseURL.absoluteString).sorted()
    }

    /// Which relay carries mail for `contact`: theirs when their card names
    /// another relay, otherwise ours. Nil when no relay is configured.
    func relayClient(for contact: Contact) -> RelayClient? {
        relayClients(for: contact).first
    }

    /// Failover order for one contact: every relay on their card (primary,
    /// then backups). Only when their card names none do we assume our own
    /// home relay — routing to a relay the recipient does not read would just
    /// strand the message there. Clients are created lazily and connect on
    /// demand; de-duplicated by canonical base URL.
    func relayClients(for contact: Contact) -> [RelayClient] {
        var seen = Set<String>()
        var out: [RelayClient] = []
        let advertised = contact.relayURLs.isEmpty
            ? [contact.relayURL].compactMap { $0 }
            : contact.relayURLs
        for raw in advertised {
            guard let base = RelayURL.normalize(raw)?.baseURL, seen.insert(base).inserted else { continue }
            if base == homeRelayURL {
                if let relayClient { out.append(relayClient) }
            } else if let client = client(forRelay: base, schemeImplicit: false) {
                out.append(client)
            }
        }
        if out.isEmpty, let relayClient {
            out.append(relayClient)
        }
        return out
    }

    /// Called on foregrounding (`scenePhase == .active`) and on network-path
    /// changes (PLAN-v5 §6.1): validate the cached sockets with a ping (never
    /// trust `.connected`), reconnect if needed, then drain + sync.
    func ensureConnected() {
        guard store.setting(SettingKey.relayURL) != nil else { return }
        if relayClient == nil {
            startRelay()
            return
        }
        Task {
            for client in relayClients.values {
                await client.validateAndReconnect()
            }
            await drainOutbox()
        }
    }

    /// `.background` (PLAN-v5 §6.4): finish in-flight sends/acks inside a
    /// background task, then close the sockets cleanly instead of leaving a
    /// half-open connection for the relay to age out.
    func flushForBackground() {
        guard let relay = relayClient, relayState != .idle else { return }
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "meshage-flush")
        Task { @MainActor [weak self] in
            await self?.drainOutbox()
            self?.flushRelayAcks()
            try? await Task.sleep(for: .milliseconds(800)) // let acks/receipts flush
            self?.relayClients.values.forEach { $0.disconnect() }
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
            guard let manager = identity as? IdentityManager else { return }
            let tlsIdentity = await manager.ensureTLSIdentity()
            listener.start(
                identity: tlsIdentity,
                advertiseAlias: manager.alias.isEmpty ? "chat" : manager.alias,
                fingerprintHex: manager.fingerprint.hexString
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
            acceptEnvelope(id: id, state: .sent)
        case let .deliveryError(notice):
            handleDeliveryError(notice)
        case let .welcome(welcome):
            // Heartbeat cadence, features and the server-time offset are
            // consumed by RelayClient (call staleness reads the offset).
            _ = welcome
        case .connected:
            registerStoredPushTokens()
            await syncRelayPolicy(force: true)
            await drainOutbox()
        }
    }

    /// Sync recipient-side relay policy: the contact allowlist (unknown-sender
    /// quarantine gate) and muted-conversation alert preferences. Best-effort;
    /// old relays ignore the additive frames.
    func syncRelayPolicy(force: Bool = false) async {
        guard let relay = relayClient, relay.state == .connected else { return }
        let allowed = Array(store.contacts.filter { !$0.isBlocked }.map(\.routingID).prefix(5_000)).sorted()
        let muted = store.conversations.filter(\.isMuted).map(\.id).sorted()
        if force || allowed != lastSyncedAllow {
            try? await relay.sendAllow(allowed)
            if relay.state == .connected { lastSyncedAllow = allowed }
        }
        if force || muted != lastSyncedMuted {
            try? await relay.sendPushPrefs(RelayPushPrefs(alertPush: true, mutedConversations: muted))
            if relay.state == .connected { lastSyncedMuted = muted }
        }
    }

    /// Bind this device's APNs / PushKit tokens to our identity on every
    /// (re)connect. PushKit hands the VoIP token over at launch — usually
    /// before the relay socket is up — and a token sent into a dead socket
    /// used to be lost until the next rotation, so the gateway never knew it.
    private func registerStoredPushTokens() {
        guard let relay = relayClient else { return }
        if let alert = store.setting("push.token") {
            Task { try? await relay.sendPushToken(kind: "alert", token: alert) }
        }
        if let voip = store.setting("push.voipToken") {
            Task { try? await relay.sendPushToken(kind: "voip", token: voip) }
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
            // Nothing else would wake the outbox: drain when the delay is up.
            scheduleDrain(after: delay)
        } else {
            if store.message(id: ref) != nil {
                store.markMessageState(messageID: ref, state: .failed)
                store.clearOutbox(messageID: ref)
            } else if let parent = store.markGroupFanout(envelopeID: ref, state: .failed) {
                // Keep the sealed bytes in the outbox (parked far in the
                // future) so tap-to-retry can resend this member's copy.
                store.updateOutbox(messageID: ref, attempts: retryAttempts(messageID: ref), nextRetryAt: Date.distantFuture.timeIntervalSince1970, error: notice.detail ?? notice.code)
                if !parent.isEmpty { store.recomputeGroupMessageState(messageID: parent) }
            } else {
                store.clearOutbox(messageID: ref)
            }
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
        let fanouts = store.groupFanouts(messageID: messageID)
        if !fanouts.isEmpty {
            // Group message: re-arm only the member copies that hard-failed.
            for fanout in fanouts where fanout.state == MessageDeliveryState.failed.rawValue {
                store.resetOutbox(messageID: fanout.envelopeID)
                _ = store.markGroupFanout(envelopeID: fanout.envelopeID, state: .sending)
            }
            store.markMessageState(messageID: messageID, state: .sending)
            store.recomputeGroupMessageState(messageID: messageID)
            Task { await drainOutbox() }
            return
        }
        store.updateOutbox(messageID: messageID, attempts: 0, nextRetryAt: 0, error: nil)
        store.markMessageState(messageID: messageID, state: .sending)
        Task { await drainOutbox() }
    }

    /// One envelope copy (1:1 or a group fan-out copy) was accepted by a peer
    /// ack or a relay confirmation: advance its message/fan-out state and drop
    /// the outbox row. Safe for control envelopes with no message row.
    private func acceptEnvelope(id: String, state: MessageDeliveryState) {
        if store.message(id: id) != nil {
            store.markMessageState(messageID: id, state: state)
        } else if let parent = store.markGroupFanout(envelopeID: id, state: state) {
            if !parent.isEmpty { store.recomputeGroupMessageState(messageID: parent) }
        }
        store.clearOutbox(messageID: id)
        inFlight.remove(id)
    }

    /// Full-jitter capped exponential (AWS study; PLAN-v5 §6.1), 1 s–60 s.
    private func retryDelay(attempts: Int) -> Double {
        let exponential = min(60.0, pow(2.0, Double(min(max(attempts, 1), 6))))
        return Double.random(in: 1..<exponential)
    }

    private var drainTimer: Task<Void, Never>?
    private var drainTimerAt: Date?

    /// Wake the outbox drain after `delay` — a retryable relay error or a
    /// failed relay write is useless if nothing ever tries again before the
    /// next reconnect or foreground.
    private func scheduleDrain(after delay: TimeInterval) {
        let fireAt = Date().addingTimeInterval(delay)
        if let existing = drainTimerAt, existing <= fireAt, drainTimer != nil { return }
        drainTimer?.cancel()
        drainTimerAt = fireAt
        drainTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard let self, !Task.isCancelled else { return }
            self.drainTimer = nil
            self.drainTimerAt = nil
            await self.drainOutbox()
        }
    }

    // MARK: Send

    func send(convID: String, text: String, replyTo: String? = nil) async {
        if store.conversation(id: convID)?.isGroup == true {
            var payload = InnerPayload(text: text)
            payload.replyTo = replyTo
            await sendGroupPayload(payload, kind: .text, convID: convID, text: text, attachmentJSON: nil)
            return
        }
        var payload = InnerPayload(text: text)
        payload.replyTo = replyTo
        await sendPayload(payload, kind: .text, convID: convID, text: text, attachmentJSON: nil)
    }

    /// Send an attachment: encrypt under a fresh random content key → upload
    /// the ciphertext to the contact's relay → announce the metadata (with
    /// the key, inside the sealed message) E2E. A placeholder bubble shows the
    /// moment the user picks media; it swaps to the real message on success or
    /// flips to failed on error. `caption` rides inside the sealed payload.
    func sendAttachment(
        convID: String, data: Data, name: String, mimeType: String,
        caption: String? = nil, durationMs: Int? = nil, replyTo: String? = nil
    ) async {
        if store.conversation(id: convID)?.isGroup == true {
            await sendGroupAttachment(
                convID: convID, data: data, name: name, mimeType: mimeType,
                caption: caption, durationMs: durationMs, replyTo: replyTo
            )
            return
        }
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity,
              !contact.isBlocked else { return }

        // Lowercase: the relay's blob store validates canonical lowercase UUIDs
        // (`BlobStore.isValidID`) — `UUID().uuidString` is UPPERCASE on Apple
        // platforms, so every attachment upload was rejected with 400.
        let blobID = UUID().uuidString.lowercased()
        let now = Date().timeIntervalSince1970
        let placeholderID = "att-\(blobID)"
        let captionText = (caption?.isEmpty == false) ? caption : nil

        let meta: AttachmentMeta
        let ciphertext: Data
        do {
            let contentKey = BlobCrypto.randomContentKey()
            ciphertext = try BlobCrypto.encrypt(data, key: contentKey)
            meta = AttachmentMeta(
                blobID: blobID,
                name: name,
                mimeType: mimeType,
                size: data.count,
                sha256: Data(SHA256.hash(data: ciphertext)).hexString,
                key: BlobCrypto.base64(contentKey),
                durationMs: durationMs
            )
        } catch {
            Logger(subsystem: "app.meshage", category: "send")
                .error("attachment encryption failed: \(String(describing: error), privacy: .public)")
            Haptics.error()
            return
        }
        let attachmentJSON = (try? JSONEncoder().encode(meta)).flatMap { String(data: $0, encoding: .utf8) }
        store.commitAttachmentPlaceholder(
            convID: convID,
            message: Message(
                id: placeholderID,
                conv: convID,
                senderRoutingID: myRoutingID,
                seq: 0, // real seq allocated after the upload/chunks (ratchet order preserved)
                ts: now * 1000,
                kind: .attachment,
                text: captionText,
                attachmentJSON: attachmentJSON,
                callJSON: nil,
                direction: "out",
                state: MessageDeliveryState.sending.rawValue,
                receivedAt: now,
                replyTo: replyTo
            )
        )

        var payload = InnerPayload(attachment: meta)
        payload.replyTo = replyTo
        if let caption, !caption.isEmpty { payload.text = caption }

        // With a live direct session the bytes ride that link as chunks right
        // behind the announcement — no relay blob at all. Anything less than
        // a full acked announce + complete chunk stream falls back to the
        // relay blob, which is also where a recipient on another network
        // fetches it from. Without a session the upload starts at once: no
        // inline dialing before the relay path.
        if directSessions[contact.routingID] != nil {
            let path = await sendPayload(
                payload, kind: .attachment, convID: convID,
                text: captionText, attachmentJSON: attachmentJSON,
                replacingPlaceholder: placeholderID
            )
            if path == .direct,
               await sendChunksDirect(ciphertext, blobID: blobID, convID: convID, contact: contact) {
                cacheSentAttachment(data, blobID: blobID)
                return
            }
        }
        // Relay path: upload first — the announcement must never arrive
        // before there is something to fetch. Without the upload there is
        // nothing to announce.
        do {
            guard let relay = relayClient(for: contact) else { throw MeshCoreError.transportClosed }
            try await blob.upload(
                ciphertext, blobID: blobID, relay: relay,
                recipient: peerBundle, progressKey: placeholderID
            )
        } catch {
            Logger(subsystem: "app.meshage", category: "send")
                .error("blob upload failed: \(String(describing: error), privacy: .public)")
            store.markMessageState(messageID: placeholderID, state: .failed)
            Haptics.error()
            return
        }
        cacheSentAttachment(data, blobID: blobID)
        await sendPayload(
            payload, kind: .attachment, convID: convID,
            text: captionText, attachmentJSON: attachmentJSON,
            replacingPlaceholder: placeholderID
        )
    }

    /// Keep plaintext of our own sent attachment locally so bubbles, the
    /// profile media grid, and offline viewing don't need to re-download it.
    private func cacheSentAttachment(_ plaintext: Data, blobID: String) {
        let url = BlobService.localURL(for: blobID)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plaintext.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            blob.markDownloaded(blobID)
        } catch {
            Logger(subsystem: "app.meshage", category: "send")
                .error("could not cache sent attachment locally: \(String(describing: error), privacy: .public)")
        }
    }

    /// Where a just-queued envelope went.
    enum SentVia: Equatable {
        /// Written to a live direct link and acked by the peer.
        case direct
        /// Handed to the contact's relay (confirmation arrives asynchronously).
        case relay
        /// Left in the outbox for a retry (no usable route right now).
        case queued
    }

    /// Text, attachment, or a control payload with a bubble of its own.
    @discardableResult
    private func sendPayload(
        _ payload: InnerPayload, kind: Message.Kind, convID: String,
        text: String?, attachmentJSON: String?,
        replacingPlaceholder placeholderID: String? = nil
    ) async -> SentVia {
        guard let queued = enqueuePayload(payload, convID: convID) else { return .queued }
        let envelope = queued.envelope
        let message = Message(
            id: envelope.id,
            conv: convID,
            senderRoutingID: myRoutingID,
            seq: envelope.seq ?? 0,
            ts: Double(envelope.ts ?? 0),
            kind: kind,
            text: text,
            attachmentJSON: attachmentJSON,
            callJSON: nil,
            direction: "out",
            state: MessageDeliveryState.sending.rawValue,
            receivedAt: Date().timeIntervalSince1970,
            replyTo: payload.replyTo
        )
        // Persist message + sealed outbox bytes in ONE transaction — a retry
        // can now resend identical bytes even after a crash (PLAN-v5 §6.2).
        let envelopeBytes = (try? envelope.encoded()) ?? Data()
        store.commitOutgoing(
            convID: convID, message: message, seq: envelope.seq ?? 0,
            nextChain: queued.chainKey.base64EncodedString(),
            replacingPlaceholder: placeholderID,
            envelopeData: envelopeBytes
        )

        // Direct first, relay fallback (PLAN §3 dialer strategy).
        Haptics.messageSent()
        return await dispatch(envelope, contact: queued.contact)
    }

    // MARK: Control payloads (reactions, edit, delete, timers)

    /// Queue and dispatch a payload that has no bubble of its own. It still
    /// owns a seq and a ratchet step, so it rides the same outbox and retry
    /// path as a message.
    @discardableResult
    private func sendControl(_ payload: InnerPayload, convID: String, contactOverride: Contact? = nil) async -> QueuedEnvelope? {
        guard let queued = enqueuePayload(payload, convID: convID, contactOverride: contactOverride),
              let data = try? queued.envelope.encoded() else { return nil }
        store.commitOutgoingControl(
            messageID: queued.envelope.id, convID: convID, seq: queued.envelope.seq ?? 0,
            nextChain: queued.chainKey.base64EncodedString(), envelopeData: data
        )
        await dispatch(queued.envelope, contact: queued.contact)
        return queued
    }

    /// Share our current display name + bio with contacts whose cards
    /// advertise `profile-1`. Rides the normal sealed control-payload path
    /// (seq + ratchet + outbox retries), so profile updates are E2E and
    /// survive offline peers like any other message.
    @discardableResult
    func publishProfile() async -> Int {
        let trimmedAlias = identity.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBio = identity.bio.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlias.isEmpty else { return 0 }
        let payload = InnerPayload(profile: ProfilePayload(alias: trimmedAlias, bio: trimmedBio))
        var shared = 0
        for contact in store.contacts where !contact.isBlocked && contact.capabilities.supports(Capability.profile) {
            guard let conv = store.conversation(peerRoutingID: contact.routingID) else { continue }
            await sendControl(payload, convID: conv.id)
            shared += 1
        }
        return shared
    }

    /// Add (non-empty `emoji`) or remove a reaction to any message in the thread.
    func sendReaction(to messageID: String, emoji: String, convID: String) async {
        let payload = InnerPayload(reaction: ReactionPayload(messageID: messageID, emoji: emoji))
        if store.conversation(id: convID)?.isGroup == true {
            // Apply locally right away too, so our own reaction shows instantly.
            store.setReaction(messageID: messageID, senderRoutingID: myRoutingID, emoji: emoji, ts: Double(nowMs))
            await sendGroupControl(payload, convID: convID)
            return
        }
        await sendControl(payload, convID: convID)
    }

    /// Replace the text of one of our messages. Shown at once; the edit
    /// payload carries the next seq like any message.
    func editMessage(_ message: Message, newText: String) async {
        guard message.isOutgoing, message.kind == .text, message.deletedAt == nil,
              !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.applyEdit(messageID: message.id, newText: newText, editedAt: Date().timeIntervalSince1970)
        let payload = InnerPayload(edit: EditPayload(messageID: message.id, text: newText))
        if store.conversation(id: message.conv)?.isGroup == true {
            await sendGroupControl(payload, convID: message.conv)
            return
        }
        await sendControl(payload, convID: message.conv)
    }

    /// Withdraw one of our messages for everyone: a local tombstone now, the
    /// delete payload to the peer like any message.
    func deleteForEveryone(_ message: Message) async {
        guard message.isOutgoing, message.deletedAt == nil else { return }
        store.applyRemoteDelete(messageID: message.id, at: Date().timeIntervalSince1970)
        let payload = InnerPayload(delete: DeletePayload(messageID: message.id))
        if store.conversation(id: message.conv)?.isGroup == true {
            await sendGroupControl(payload, convID: message.conv)
            return
        }
        await sendControl(payload, convID: message.conv)
    }

    /// Change the thread's disappearing-message timer (0 = off). Applies here
    /// immediately; the peer is told in-band.
    func setDisappearing(convID: String, seconds: Int) async {
        store.setDisappearSeconds(convID: convID, seconds: seconds)
        store.appendSystem(
            convID: convID, id: "disappear-\(UUID().uuidString)",
            text: Self.disappearNotice(seconds, byMe: true),
            incoming: false, ts: Date().timeIntervalSince1970 * 1000
        )
        let payload = InnerPayload(disappear: DisappearingTimer(seconds: seconds))
        if store.conversation(id: convID)?.isGroup == true {
            await sendGroupControl(payload, convID: convID)
            return
        }
        await sendControl(payload, convID: convID)
    }

    static func disappearNotice(_ seconds: Int, byMe: Bool) -> String {
        let who = byMe ? "You" : "Your contact"
        guard seconds > 0 else { return "\(who) turned off disappearing messages" }
        let interval: String
        switch seconds {
        case ..<3600: interval = "\(seconds / 60) minute\(seconds / 60 == 1 ? "" : "s")"
        case ..<86_400: interval = "\(seconds / 3600) hour\(seconds / 3600 == 1 ? "" : "s")"
        default: interval = "\(seconds / 86_400) day\(seconds / 86_400 == 1 ? "" : "s")"
        }
        return "\(who) set disappearing messages to \(interval)"
    }

    // MARK: Identity handoff (PLAN §2)

    /// Before this device switches to a new identity: tell every contact who
    /// the successor is. The handoffs are sealed and signed with the OLD
    /// identity (still current here) and queued in the outbox like any
    /// message, so a failed send retries after the switch — the outbox holds
    /// the sealed bytes, not a key reference. Returns how many were queued.
    @discardableResult
    func queueIdentityHandoff(to successor: IdentityPublicBundle) -> Int {
        var queued = 0
        for contact in store.contacts where !contact.isBlocked {
            guard let conv = store.conversation(peerRoutingID: contact.routingID) else { continue }
            guard let item = enqueuePayload(InnerPayload(handoff: IdentityHandoffPayload(pub: successor.base64)), convID: conv.id),
                  let data = try? item.envelope.encoded() else { continue }
            store.commitOutgoingControl(
                messageID: item.envelope.id, convID: conv.id, seq: item.envelope.seq ?? 0,
                nextChain: item.chainKey.base64EncodedString(), envelopeData: data
            )
            queued += 1
        }
        Task { await drainOutbox() }
        return queued
    }

    // MARK: Sealing

    /// Allocate the next seq, seal (binding the body to the envelope header
    /// when the peer advertises `aadBody`), sign, and attach the sealed
    /// notification preview. Nothing is persisted here — the caller commits.
    private func enqueuePayload(_ payload: InnerPayload, convID: String, contactOverride: Contact? = nil) -> QueuedEnvelope? {
        guard let conv = store.conversation(id: convID),
              let contact = contactOverride ?? store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity else { return nil }
        guard !contact.isBlocked else { return nil }

        // 1. Allocate seq; stored send chain = key of the last message sent
        //    (nil = first message in this direction).
        guard let (seq, previousChain) = store.reserveOutgoing(convID: convID) else { return nil }
        guard let session = try? identity.session(with: peerBundle, context: myRoutingID) else {
            store.releaseOutgoing(convID: convID, previousChain: previousChain)
            return nil
        }
        let chainKey = previousChain.map(PairwiseSession.nextChainKey) ?? session.initialChainKey

        // 2. Seal + sign. A bound ("v2") body only goes to peers whose card
        //    says they can open one; older peers would see it as unreadable.
        var envelope = Envelope(
            type: .msg,
            to: peerBundle.base64,
            conv: convID,
            seq: seq,
            ts: nowMs,
            sender: identity.bundle.base64
        )
        let bindsHeader = contact.capabilities.supports(Capability.aadBody)
        let aad = bindsHeader ? (try? envelope.headerBytes()) : nil
        guard let body = try? session.seal(payload: payload, chainKey: chainKey, aad: aad) else {
            store.releaseOutgoing(convID: convID, previousChain: previousChain)
            return nil
        }
        envelope.body = body
        do {
            try envelope.sign(with: identity.keystore)
        } catch {
            store.releaseOutgoing(convID: convID, previousChain: previousChain)
            return nil
        }
        // Unsigned optional field, set after signing: byte-identical to what
        // older builds produce, and invisible to peers that ignore it.
        envelope.push = pushPreview(for: payload, envelopeID: envelope.id, convID: convID, peer: peerBundle)
        return QueuedEnvelope(envelope: envelope, contact: contact, chainKey: chainKey)
    }

    /// The notification text for one outgoing message, sealed to the
    /// recipient's identity key (PLAN-v5 §6.4, decision D2). The relay copies
    /// it into the push; only the recipient's device can open it. Absent when
    /// the user turned previews off, and for payloads with nothing to preview.
    private func pushPreview(
        for payload: InnerPayload, envelopeID: String, convID: String,
        peer: IdentityPublicBundle, previewConv: String? = nil
    ) -> String? {
        guard store.setting(SettingKey.pushPreviews) != "0" else { return nil }
        let kind: PushPreview.Kind
        switch payload.kind {
        case .text:
            kind = .text
        case .attachmentMeta:
            kind = (payload.attachment?.mimeType ?? "").hasPrefix("image/") ? .photo : .file
        default:
            return nil
        }
        // `conv` in the preview is OUR routing id (= the receiver's key for
        // this thread): conversation ids are local to each device, so the
        // receiver could not resolve its own thread from ours. A tap opens
        // the conversation whose peer is this id. Group messages use the
        // shared group id instead, which every member's device can resolve.
        let preview = PushPreviewCodec.make(
            id: envelopeID, sender: identity.alias.isEmpty ? "Meshage" : identity.alias,
            conv: previewConv ?? myRoutingID, kind: kind, text: payload.text
        )
        return try? PushPreviewCodec.seal(preview, to: peer, keystore: identity.keystore)
    }

    /// Direct first, relay fallback (PLAN §3 dialer strategy) for a freshly
    /// queued envelope. Only a peer ack over the direct link counts as
    /// delivered there; anything else also goes to the relay, where the
    /// recipient's dedupe drops the second copy.
    @discardableResult
    private func dispatch(_ envelope: Envelope, contact: Contact) async -> SentVia {
        // "Direct first" now means: reuse a live direct session. Without one,
        // the envelope goes straight to the relay (the durable, always-available
        // path) while a background warm-up dial tries to open a direct session
        // for the next send. Synchronously dialing first — up to 3 s + 8 s when
        // the card's endpoints were stale — made every send when apart feel stuck.
        if directSessions[contact.routingID] != nil {
            let outcome = await sendDirect(envelope, contact: contact, waitAck: true)
            if outcome.acked {
                noteDelivered(messageID: envelope.id, contact: contact, endpoint: outcome.endpoint)
                return .direct
            }
        }
        await sendViaRelay(envelope, contact: contact)
        warmDialInBackground(contact: contact)
        return inFlight.contains(envelope.id) ? .relay : .queued
    }

    /// Send over the live direct link, if there is one. Never dials — dialing
    /// happens in `warmDialInBackground` so a send never waits on it.
    private func sendDirect(_ envelope: Envelope, contact: Contact, waitAck: Bool) async -> DirectOutcome {
        guard let session = directSessions[contact.routingID] else {
            return DirectOutcome(connected: false, acked: false, endpoint: nil)
        }
        do {
            try await session.transport.send(envelope)
            let acked = waitAck ? await awaitDirectAck(envelope.id) : false
            return DirectOutcome(connected: true, acked: acked, endpoint: contact.lastGood)
        } catch {
            // The peer went away without a clean close.
            dropDirectSession(contact.routingID)
            return DirectOutcome(connected: false, acked: false, endpoint: nil)
        }
    }

    /// Dial, handshake, and register a direct session for `contact` (reusing
    /// nothing). Returns the endpoint that answered, or nil.
    @discardableResult
    private func dialDirectSession(contact: Contact) async -> Endpoint? {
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
            if let workingEndpoint { lastGood[contact.routingID] = workingEndpoint }
            return workingEndpoint
        } catch {
            Logger(subsystem: "app.meshage", category: "send")
                .debug("direct path failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Background dial bookkeeping: one dial per contact at a time; a failed
    /// attempt cools down for a minute, and even successful links are not
    /// re-dialed more than once every few seconds (stale endpoints on a card
    /// used to cost 3–11 s on every send).
    private var lastDialAttempt: [String: Date] = [:]
    private var lastDialFailure: [String: Date] = [:]
    private var dialing: Set<String> = []
    private static let dialCooldown: TimeInterval = 60
    private static let dialMinInterval: TimeInterval = 5

    /// Warm-up dial: called when a conversation opens and after relay sends so
    /// a live direct session is ready — the next send then skips the relay.
    func warmDirectSession(convID: String) {
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              !contact.isBlocked else { return }
        warmDialInBackground(contact: contact)
    }

    /// Try to open a direct session in the background. No-op with a live
    /// session, no endpoints on the card, a dial already running, or a recent
    /// failure.
    private func warmDialInBackground(contact: Contact) {
        let id = contact.routingID
        guard directSessions[id] == nil, !dialing.contains(id) else { return }
        let now = Date()
        if let failed = lastDialFailure[id], now.timeIntervalSince(failed) < Self.dialCooldown { return }
        if let attempted = lastDialAttempt[id], now.timeIntervalSince(attempted) < Self.dialMinInterval { return }
        let candidates = DialerPlan.candidates(contactEndpoints: contact.endpoints, lastGood: contact.lastGood)
        guard !candidates.isEmpty else { return }
        dialing.insert(id)
        lastDialAttempt[id] = now
        Task { [weak self] in
            guard let self else { return }
            let endpoint = await self.dialDirectSession(contact: contact)
            if endpoint != nil {
                self.lastDialFailure[id] = nil
            } else {
                self.lastDialFailure[id] = Date()
            }
            self.dialing.remove(id)
        }
    }

    /// Stream an attachment's ciphertext over a live direct link as chunks.
    /// Returns false when any chunk could not be written (the caller then
    /// falls back to the relay blob).
    private func sendChunksDirect(_ ciphertext: Data, blobID: String, convID: String, contact: Contact) async -> Bool {
        guard let session = directSessions[contact.routingID] else { return false }
        for chunk in Chunker.split(ciphertext, blobID: blobID) {
            guard let payload = try? JSONEncoder().encode(chunk) else { return false }
            var envelope = Envelope(
                type: .chunk, to: contact.bundle, conv: convID,
                sender: identity.bundle.base64, body: payload
            )
            guard (try? envelope.sign(with: identity.keystore)) != nil else { return false }
            do {
                try await session.transport.send(envelope)
            } catch {
                dropDirectSession(contact.routingID)
                return false
            }
        }
        return true
    }

    /// Wait for the peer's `.ack` over the direct link (the receive loop
    /// resolves it), bounded by `directAckTimeout`. Returns whether it came.
    private func awaitDirectAck(_ envelopeID: String) async -> Bool {
        if directAcked.contains(envelopeID)
            || store.messageState(messageID: envelopeID) == MessageDeliveryState.sent.rawValue {
            directAcked.remove(envelopeID)
            return true
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            directAckWaiters[envelopeID] = cont
            Task { [weak self] in
                try? await Task.sleep(for: self?.directAckTimeout ?? Self.directAckTimeout)
                self?.resolveDirectAck(envelopeID)
            }
        }
        return directAcked.remove(envelopeID) != nil
    }

    private func resolveDirectAck(_ envelopeID: String) {
        directAckWaiters.removeValue(forKey: envelopeID)?.resume()
    }

    private func noteDelivered(messageID: String, contact: Contact, endpoint: Endpoint?) {
        acceptEnvelope(id: messageID, state: .sent)
        if let endpoint {
            store.recordLastGood(routingID: contact.routingID, endpoint: endpoint)
            lastGood[contact.routingID] = endpoint
        }
        reachability[contact.routingID] = .direct(endpoint?.kind ?? .lan)
    }

    /// Hand the sealed envelope to the contact's relay. Confirmation arrives
    /// later as `relayReceived`; the message STAYS in the outbox until then,
    /// so a lost frame or a dead relay is retried, never silently "sent"
    /// (PLAN-v5 §4.1).
    private func sendViaRelay(_ envelope: Envelope, contact: Contact) async {
        let candidates = relayClients(for: contact)
        guard !candidates.isEmpty else {
            Logger(subsystem: "app.meshage", category: "send")
                .info("no relay configured — message queued in the outbox")
            return
        }
        // Failover: try every connected relay in card order (primary first),
        // falling back to backups and finally our home relay.
        var attempted = false
        for relay in candidates where relay.state == .connected {
            attempted = true
            do {
                try await relay.route(envelope)
                inFlight.insert(envelope.id)
                return
            } catch {
                continue
            }
        }
        if attempted {
            let delay = retryDelay(attempts: 1)
            store.updateOutbox(
                messageID: envelope.id,
                attempts: 1,
                nextRetryAt: Date().timeIntervalSince1970 + delay,
                error: "relay write failed"
            )
            scheduleDrain(after: delay)
        } else {
            // Nothing connected yet: kick the primary; its .connected event
            // drains the outbox (the row stays due now).
            candidates.first?.connect()
        }
    }

    // MARK: Outbox drain (PLAN-v5 §6.2)

    /// Retry everything queued. Triggered by send, relay connect, foreground.
    /// Sends per conversation in seq order (outbox is nextRetryAt-ordered);
    /// direct fast-path for contacts with a live session, relay otherwise.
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
        // Relays that refused a write this round: skip their remaining items
        // instead of hammering a dead socket, but keep draining other relays.
        var backoffRelays: Set<String> = []
        for item in items {
            guard !inFlight.contains(item.messageID) else { continue }
            guard let data = item.envelopeData, let envelope = try? Envelope.decode(data) else {
                // Pre-v5 row without sealed bytes — not resendable.
                store.markMessageState(messageID: item.messageID, state: .failed)
                store.clearOutbox(messageID: item.messageID)
                continue
            }
            guard let conv = store.conversation(id: item.conv) else {
                store.clearOutbox(messageID: item.messageID)
                continue
            }
            // Group fan-out rows carry the member's envelope; resolve the
            // recipient from `envelope.to` (the group member) instead of the
            // conversation's peer (groups have none).
            let contact: Contact?
            if conv.isGroup {
                contact = envelope.to
                    .flatMap { IdentityPublicBundle(base64: $0) }
                    .flatMap { $0.fingerprint?.hexString }
                    .flatMap { store.memberContact(routingID: $0, in: conv) }
            } else {
                contact = store.contact(routingID: conv.peerRoutingID)
            }
            guard let contact, !contact.isBlocked else {
                store.clearOutbox(messageID: item.messageID)
                continue
            }

            inFlight.insert(item.messageID)
            if directSessions[contact.routingID] != nil {
                let outcome = await sendDirect(envelope, contact: contact, waitAck: true)
                if outcome.acked {
                    noteDelivered(messageID: item.messageID, contact: contact, endpoint: outcome.endpoint)
                    continue
                }
            }

            // Failover order for this contact: their card relays, then home.
            let candidates = relayClients(for: contact)
            guard !candidates.isEmpty else {
                inFlight.remove(item.messageID)
                continue
            }
            let connected = candidates.filter { $0.state == .connected && !backoffRelays.contains($0.baseURL.absoluteString) }
            if connected.isEmpty {
                // Wait for a .connected event instead of churning; kick the
                // first not-yet-connected relay so one is on its way.
                candidates.first(where: { $0.state != .connected && $0.state != .connecting })?.connect()
                inFlight.remove(item.messageID)
                continue
            }
            var routed = false
            var lastError: String?
            var failedRelayKey: String?
            for relay in connected {
                let relayKey = relay.baseURL.absoluteString
                do {
                    try await relay.route(envelope)
                    // Stays in outbox + inFlight until relayReceived / error.
                    routed = true
                    break
                } catch {
                    lastError = error.localizedDescription
                    failedRelayKey = relayKey
                }
            }
            if routed { continue }
            inFlight.remove(item.messageID)
            let attempts = item.attempts + 1
            let delay = retryDelay(attempts: attempts)
            store.updateOutbox(
                messageID: item.messageID,
                attempts: attempts,
                nextRetryAt: Date().timeIntervalSince1970 + delay,
                error: lastError ?? "relay write failed"
            )
            if let failedRelayKey { backoffRelays.insert(failedRelayKey) } // don't hammer a dead relay this round
            scheduleDrain(after: delay)
        }
    }

    // MARK: Direct sessions

    func registerDirectSession(routingID: String, transport: any PeerTransport) {
        if let old = directSessions[routingID] {
            // Replace, closing the old link: a cancelled receive loop used to
            // leave its TLS connection open for good.
            old.receiveLoop.cancel()
            Task { await old.transport.close() }
        }
        let loop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let envelope = try await transport.receive()
                    guard let self, !Task.isCancelled else { return }
                    await self.handleIncoming(envelope, via: .direct(routingID))
                } catch {
                    await self?.dropDirectSession(routingID)
                    return
                }
            }
        }
        directSessions[routingID] = DirectSession(routingID: routingID, transport: transport, receiveLoop: loop)
        reachability[routingID] = .direct(.lan)
    }

    /// Whether a live direct session to `routingID` exists right now.
    var directSessionRoutes: Set<String> { Set(directSessions.keys) }

    func dropDirectSession(_ routingID: String) {
        guard let session = directSessions.removeValue(forKey: routingID) else { return }
        session.receiveLoop.cancel()
        Task { await session.transport.close() }
        reachability[routingID] = .offline
        // The link is gone: the next send may warm a fresh one right away.
        lastDialAttempt[routingID] = nil
    }

    // MARK: Receive

    enum IncomingVia {
        case direct(String)
        case relay
        /// Re-handled from local storage (an accepted message request): the
        /// relay copy was already acked when it was staged.
        case replay
    }

    func handleIncoming(_ envelope: Envelope, via: IncomingVia) async {
        // Transport acks are unsigned by design: a peer acks an envelope id
        // over a direct link whose both ends the pinned handshake already
        // authenticated, and "I persisted your envelope" is only useful to
        // the sender. Handled before the signature gate — which used to drop
        // every direct ack on the floor.
        if envelope.type == .ack {
            handleDirectAck(envelope)
            return
        }
        // 1. Signature — unsigned or broken envelopes never reach storage.
        //    From the relay the envelope is acked on the way out: the relay
        //    verified its signature at routing time, so this copy is corrupt
        //    and redelivering it forever helps nobody.
        guard envelope.verifySignature(), let senderBundle = envelope.senderBundle,
              let senderFp = senderBundle.fingerprint else {
            if case .relay = via {
                queueRelayAck(envelope.id)
            }
            return
        }
        let senderRoutingID = senderFp.hexString
        let contact = store.contact(routingID: senderRoutingID)

        switch envelope.type {
        case .msg:
            // 2. Block list (App Store 1.2 scope, PLAN §9): blocked senders
            //    get no storage, no surface. Over the relay the copy is acked
            //    so it stops coming back; the relay-side blocklist drops the
            //    next one at the door.
            //    A sender who is not a contact but shares a group with us is a
            //    known group member: accept their group payloads (and create
            //    the hidden pairwise ratchet row they ride on).
            let resolvedContact: Contact?
            if let contact {
                resolvedContact = contact
            } else if let member = store.memberContact(routingID: senderRoutingID) {
                _ = store.ensureRatchetConversation(peerRoutingID: senderRoutingID)
                resolvedContact = member
            } else {
                resolvedContact = nil
            }
            let handled: Bool
            if let resolvedContact, !resolvedContact.isBlocked {
                handled = await handleContentEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID, contact: resolvedContact)
            } else if resolvedContact == nil {
                handled = await handleUnknownSender(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
            } else {
                handled = true
                if case .relay = via {
                    try? await relayClient?.sendRelayAck([envelope.id])
                }
                return
            }
            // 3. Ack only after the local commit decision is made — an
            //    unacked envelope is redelivered by the next fetch, a
            //    prematurely acked one is gone forever (PLAN-v5 §4.2/R8).
            if handled { await ackConsumed(envelope, via: via) }
        case .endpoints:
            guard let contact, !contact.isBlocked else { return }
            if await handleContentEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID, contact: contact) {
                await ackConsumed(envelope, via: via)
            }
        case .call:
            await handleCallEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
            // Call signaling is ephemeral and has no redelivery value (a
            // dropped offer is stale anyway) — ack or the inbox would keep it
            // queued and re-stream it on every reconnect forever.
            await ackConsumed(envelope, via: via)
        case .ack:
            handleDirectAck(envelope)
        case .receipt:
            await handleReceiptEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
            await ackConsumed(envelope, via: via)
        case .typing:
            showTyping(senderRoutingID)
        case .chunk:
            handleChunk(envelope)
            await ackConsumed(envelope, via: via)
        default:
            break
        }
    }

    /// The peer persisted one of our envelopes and said so over the direct
    /// link: that is a "sent" (PLAN-v5 §4.1) — the ack, never the socket write.
    private func handleDirectAck(_ envelope: Envelope) {
        directAcked.insert(envelope.id)
        resolveDirectAck(envelope.id)
        acceptEnvelope(id: envelope.id, state: .sent)
    }

    /// Ack a consumed envelope: relay ack frame (deletes the inbox row) or
    /// direct transport ack. Only called after handling — never on a drop
    /// the sender must not learn about.
    private func ackConsumed(_ envelope: Envelope, via: IncomingVia) async {
        switch via {
        case .relay:
            queueRelayAck(envelope.id)
        case let .direct(routingID):
            if let transport = directSessions[routingID]?.transport {
                try? await transport.send(Envelope(type: .ack, id: envelope.id))
            }
        case .replay:
            break
        }
    }

    /// Relay acks are coalesced into one frame per short window: a backlog
    /// drain used to send one ack frame per message.
    private func queueRelayAck(_ id: String) {
        pendingRelayAcks.append(id)
        if pendingRelayAcks.count >= Self.ackBatchSize {
            flushRelayAcks()
            return
        }
        guard ackFlushTask == nil else { return }
        ackFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.flushRelayAcks()
        }
    }

    private func flushRelayAcks() {
        ackFlushTask?.cancel()
        ackFlushTask = nil
        guard !pendingRelayAcks.isEmpty, let relay = relayClient else { return }
        let ids = pendingRelayAcks
        pendingRelayAcks = []
        Task { try? await relay.sendRelayAck(ids) }
    }

    // MARK: Message requests (senders who are not contacts)

    /// A `.msg` from an unknown identity. The pairwise session needs only the
    /// two identity keys, so a real first message decrypts; it is kept as a
    /// request until the user decides. Anything else (not for us, tampered,
    /// a type this build cannot show) is dropped — and either way acked, since
    /// an un-acked envelope would be redelivered on every reconnect until it
    /// expired at the relay.
    private func handleUnknownSender(
        _ envelope: Envelope, senderBundle: IdentityPublicBundle, senderRoutingID: String
    ) async -> Bool {
        guard let body = envelope.body,
              envelope.seq == 1 || envelope.seq == nil, // only the opening line of a thread starts a request
              let session = try? identity.session(with: senderBundle, context: senderRoutingID),
              let payload = try? session.openPayload(body, chainKey: session.initialChainKey, aad: try? envelope.headerBytes()),
              payload.kind == .text || payload.kind == .attachmentMeta,
              let data = try? envelope.encoded() else { return true }
        let preview = payload.kind == .text
            ? PushPreviewCodec.snippet(payload.text ?? "")
            : (payload.attachment?.mimeType ?? "").hasPrefix("image/") ? "Photo" : "Attachment"
        store.stageRequest(MessageRequest(
            id: envelope.id,
            senderRoutingID: senderRoutingID,
            senderBundle: senderBundle.base64,
            envelopeData: data,
            preview: preview,
            ts: Double(envelope.ts ?? 0)
        ))
        return true
    }

    /// Accept every request from `senderRoutingID`: add the contact, then
    /// replay the staged envelopes through the normal receive path so ratchet
    /// position, dedupe and receipts behave exactly as for any message.
    func acceptRequests(from senderRoutingID: String) async {
        let requests = store.messageRequests(from: senderRoutingID)
        guard let first = requests.first,
              let bundle = IdentityPublicBundle(base64: first.senderBundle) else { return }
        if store.contact(routingID: senderRoutingID) == nil {
            store.addContact(from: ContactCard(
                pub: bundle.base64,
                alias: String(senderRoutingID.prefix(8)),
                caps: nil
            ))
        }
        for request in requests {
            store.deleteRequest(id: request.id)
            if let envelope = try? Envelope.decode(request.envelopeData) {
                await handleIncoming(envelope, via: .replay)
            }
        }
    }

    /// Decline: forget the requests. Nothing reaches the sender.
    func declineRequests(from senderRoutingID: String) {
        store.purgeRequests(from: senderRoutingID)
    }

    /// Decline and have the relay drop this sender's mail at the door from
    /// now on (they still see a normal durable confirmation).
    func blockRequests(from senderRoutingID: String) {
        declineRequests(from: senderRoutingID)
        Task { try? await relayClient?.sendBlock([senderRoutingID]) }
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

    /// Deliver one call-signaling envelope: an open direct session first, then
    /// the relay socket. Signaling is latency-sensitive and a fresh direct
    /// dial (3 s + 8 s timeouts) delayed every offer and hang-up by up to 11 s
    /// when peers were apart (PLAN-v5 root cause C1). No ack wait; the relay
    /// confirms like any envelope, and call signals have no outbox row.
    func deliverCallEnvelope(_ envelope: Envelope, contact: Contact) async {
        if await sendDirect(envelope, contact: contact, waitAck: false).connected {
            return
        }
        guard let relay = relayClient(for: contact) else {
            Logger(subsystem: "app.meshage", category: "call")
                .info("no relay client — signal undelivered")
            return
        }
        if relay.state != .connected {
            relay.connect()
            for _ in 0..<12 {
                if relay.state == .connected { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        guard relay.state == .connected else {
            Logger(subsystem: "app.meshage", category: "call").info("relay not connected — call signal dropped")
            return
        }
        do {
            try await relay.route(envelope)
        } catch {
            Logger(subsystem: "app.meshage", category: "call")
                .error("relay signal delivery failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Content envelopes (ordering + gaps)

    /// Handle one msg/endpoints envelope from a contact. Returns true when the
    /// envelope was consumed (persisted, duplicate, or given up on) — i.e.
    /// safe to ack; false when it must be redelivered (undecryptable so far:
    /// the key state may still catch up).
    private func handleContentEnvelope(
        _ envelope: Envelope,
        senderBundle: IdentityPublicBundle,
        senderRoutingID: String,
        contact: Contact
    ) async -> Bool {
        guard let conv = store.conversation(peerRoutingID: senderRoutingID) else { return true }

        // Dedupe (id) — relays may redeliver; control payloads have no row.
        guard store.message(id: envelope.id) == nil else { return true }
        let incomingSeq = envelope.seq ?? (conv.recvSeqWatermark + 1)
        let isEndpointUpdate = envelope.type == .endpoints

        guard let body = envelope.body else { return true }
        // Message bodies ride the per-direction hash ratchet (context = sender
        // routing ID); endpoint updates use a separate static context so they
        // never consume ratchet positions.
        let session = try? identity.session(
            with: senderBundle,
            context: isEndpointUpdate ? "endpoints/\(senderRoutingID)" : senderRoutingID
        )
        // A session this device cannot derive means the peer's keys are not
        // what we think they are — the envelope is unreadable for good.
        guard let session else { return true }

        let chain: Data
        if isEndpointUpdate {
            chain = session.initialChainKey
        } else {
            guard let derived = chainKey(for: incomingSeq, conv: conv, session: session) else {
                // Below the watermark with no stashed key: duplicate or replay.
                return true
            }
            chain = derived
        }

        guard let payload = try? session.openPayload(body, chainKey: chain, aad: try? envelope.headerBytes()) else {
            return await handleUndecryptable(envelope, conv: conv, seq: incomingSeq, session: session, isEndpointUpdate: isEndpointUpdate)
        }
        decryptAttempts[envelope.id] = nil
        cancelRetryFetch(envelope.id)
        // A bound body opens only with this exact header: proof the peer
        // speaks `aadBody` even if its card predates `caps`.
        if PairwiseSession.isBoundBody(body) {
            store.addCapability(Capability.aadBody, to: senderRoutingID)
        }

        let now = Date().timeIntervalSince1970
        let eventTs = Double(envelope.ts ?? nowMs)

        // Group membership / name sync arrives as a control payload on the
        // sender's pairwise ratchet: apply it to the group store (creating the
        // local group thread for a new member) and advance the ratchet only.
        if payload.kind == .groupInfo, let info = payload.group {
            var newWatermark = conv.recvSeqWatermark
            var newChain: Data?
            if !isEndpointUpdate {
                let advanced = advanceWatermark(conv: conv, upto: incomingSeq, session: session)
                newWatermark = advanced.watermark
                newChain = advanced.chain
            }
            _ = try? await store.database.dbWriter.write { db in
                guard var updated = try Conversation.fetchOne(db, key: conv.id) else { return }
                if let newChain, updated.recvSeqWatermark == conv.recvSeqWatermark, newWatermark > updated.recvSeqWatermark {
                    updated.recvSeqWatermark = newWatermark
                    updated.recvChain = newChain.base64EncodedString()
                    try updated.save(db)
                }
            }
            if let applied = store.applyGroupInfo(info, senderRoutingID: senderRoutingID, ts: eventTs) {
                let senderName = store.memberAlias(routingID: senderRoutingID, in: applied.conversation)
                if applied.created {
                    store.appendSystem(
                        convID: applied.conversation.id, id: "group-add-\(envelope.id)",
                        text: "\(senderName) added you to “\(applied.conversation.title)”",
                        incoming: true, ts: eventTs
                    )
                } else if applied.changed {
                    store.appendSystem(
                        convID: applied.conversation.id, id: "group-update-\(envelope.id)",
                        text: "\(senderName) updated the group",
                        incoming: true, ts: eventTs
                    )
                }
            }
            return true
        }

        // Where does this payload land? Group-scoped payloads (payload.groupID)
        // go to the group conversation named by that id; everything else stays
        // in the 1:1 thread with the sender. Ratchet state always lives on the
        // 1:1 conversation row with the sender.
        var targetConv = conv
        var wireID: String? = nil
        var rowID = envelope.id
        if let groupID = payload.groupID, !groupID.isEmpty {
            guard let groupConv = store.groupConversation(groupID: groupID) else {
                // Group state hasn't reached us (missed group-info): consume the
                // envelope so the relay stops redelivering it.
                return true
            }
            targetConv = groupConv
            wireID = envelope.id
            rowID = payload.groupMessageID ?? envelope.id
            if store.message(id: rowID) != nil { return true }
        }

        // Advance the watermark over every position now known, and persist
        // the message, in one transaction. A late gap message never moves the
        // watermark past a still-missing position (PLAN-v5 R10).
        var newWatermark = conv.recvSeqWatermark
        var newChain: Data?
        if !isEndpointUpdate {
            let advanced = advanceWatermark(conv: conv, upto: incomingSeq, session: session)
            newWatermark = advanced.watermark
            newChain = advanced.chain
        }

        // Text, attachments and kinds this build cannot name get a row;
        // control payloads (reaction, edit, delete, …) only move the ratchet.
        let visible = messageKind(for: payload) != .system || !payload.kind.isKnown
        let message: Message? = visible ? Message(
            id: rowID,
            conv: targetConv.id,
            senderRoutingID: senderRoutingID,
            seq: incomingSeq,
            ts: eventTs,
            kind: messageKind(for: payload),
            text: payloadText(payload),
            attachmentJSON: payload.attachment.flatMap {
                (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) }
            },
            callJSON: nil,
            direction: "in",
            state: "delivered",
            receivedAt: now,
            replyTo: payload.replyTo,
            wireID: wireID
        ) : nil
        let bumpsUnread = payload.kind == .text || payload.kind == .attachmentMeta
        _ = try? await store.database.dbWriter.write { db in
            // Only from the watermark we read: never backward, and never over
            // a concurrent writer's newer position.
            if let newChain, var ratchet = try Conversation.fetchOne(db, key: conv.id),
               ratchet.recvSeqWatermark == conv.recvSeqWatermark, newWatermark > ratchet.recvSeqWatermark {
                ratchet.recvSeqWatermark = newWatermark
                ratchet.recvChain = newChain.base64EncodedString()
                try ratchet.save(db)
            }
            if message != nil, var target = try Conversation.fetchOne(db, key: targetConv.id) {
                target.lastMessageAt = now
                if bumpsUnread { target.unreadCount += 1 }
                try target.save(db)
            }
            if var saved = message { try saved.save(db) }
        }

        // Chunks can beat their announcement over a direct link; the metadata
        // that verifies and decrypts them just landed.
        if let blobID = payload.attachment?.blobID {
            Task { await finishChunkedAttachment(blobID: blobID) }
        }

        // Delivered receipt (sealed, direct or relay — PLAN-v5 §6.3) for
        // content only; control payloads and endpoint updates don't receipt.
        if bumpsUnread, !isEndpointUpdate {
            Task { await sendReceipt(to: contact, ids: [envelope.id], state: .delivered) }
        }

        switch payload.kind {
        case .endpointUpdate:
            if let endpoints = payload.endpoints {
                store.updateEndpoints(routingID: senderRoutingID, endpoints: endpoints, replace: false)
            }
        case .reaction:
            if let reaction = payload.reaction {
                store.setReaction(messageID: reaction.messageID, senderRoutingID: senderRoutingID, emoji: reaction.emoji, ts: Double(envelope.ts ?? 0))
            }
        case .delete:
            // Only the author may withdraw a message.
            if let target = payload.delete?.messageID, let row = store.message(id: target),
               row.conv == targetConv.id, row.senderRoutingID == senderRoutingID {
                store.applyRemoteDelete(messageID: target, at: eventTs)
            }
        case .edit:
            if let edit = payload.edit, let row = store.message(id: edit.messageID),
               row.conv == targetConv.id, row.senderRoutingID == senderRoutingID {
                store.applyEdit(messageID: edit.messageID, newText: edit.text, editedAt: eventTs)
            }
        case .disappear:
            if let timer = payload.disappear {
                store.setDisappearSeconds(convID: targetConv.id, seconds: timer.seconds)
                store.appendSystem(
                    convID: targetConv.id, id: "disappear-\(envelope.id)",
                    text: Self.disappearNotice(timer.seconds, byMe: false),
                    incoming: true, ts: eventTs
                )
            }
        case .identityHandoff:
            if let handoff = payload.handoff {
                applyHandoff(handoff, convID: conv.id, senderRoutingID: senderRoutingID, ts: eventTs)
            }
        case .profile:
            if let profile = payload.profile {
                store.updateProfile(routingID: senderRoutingID, alias: profile.alias, bio: profile.bio)
            }
        case .groupInfo:
            break // handled above
        default:
            break
        }
        return true
    }

    private func messageKind(for payload: InnerPayload) -> Message.Kind {
        switch payload.kind {
        case .text: return .text
        case .attachmentMeta: return .attachment
        default: return .system
        }
    }

    private func payloadText(_ payload: InnerPayload) -> String? {
        switch payload.kind {
        case .text, .attachmentMeta: return payload.text
        case .unknown: return "Sent something this version of Meshage can't show"
        default: return nil
        }
    }

    /// The sender moved to a new device: re-link the contact to the successor
    /// identity and restart the ratchet for this thread. History stays; the
    /// old key never leaves the old device's Secure Enclave (PLAN §2).
    private func applyHandoff(_ handoff: IdentityHandoffPayload, convID: String, senderRoutingID: String, ts: Double) {
        guard let successor = handoff.successor, let fp = successor.fingerprint else { return }
        guard store.contact(routingID: fp.hexString) == nil else { return } // already known
        let name = store.contact(routingID: senderRoutingID)?.displayName ?? String(senderRoutingID.prefix(8))
        store.applyIdentityHandoff(from: senderRoutingID, to: successor)
        // The ratchet restarted with the new key: nothing stashed for the old
        // session can be used again.
        pendingChains[convID] = nil
        receivedSeqs[convID] = nil
        store.appendSystem(
            convID: convID, id: "handoff-\(fp.hexString.prefix(8))",
            text: "\(name) moved to a new device. Compare safety numbers again.",
            incoming: true, ts: ts
        )
    }

    /// Key of ratchet position `watermark + 1`. Position 1 is the session root
    /// itself (the first message is keyed by the root); afterwards each step
    /// is `nextChainKey`. The stored `recvChain` is the key of position
    /// `watermark`.
    private func firstChainKey(conv: Conversation, session: PairwiseSession) -> Data {
        if conv.recvSeqWatermark > 0, let stored = conv.recvChain.flatMap({ Data(base64Encoded: $0) }) {
            return PairwiseSession.nextChainKey(stored)
        }
        return session.initialChainKey
    }

    /// Chain key for `seq`: from the stash when it is a late arrival below the
    /// watermark, otherwise derived forward from the stored chain. Stashes
    /// the skipped positions on the way so a late message still decrypts.
    private func chainKey(for seq: Int, conv: Conversation, session: PairwiseSession) -> Data? {
        let convID = conv.id
        if pendingChains[convID] == nil {
            pendingChains[convID] = store.loadGapChains(convID: convID)
        }
        if seq <= conv.recvSeqWatermark {
            return pendingChains[convID]?[seq]
        }
        // chain(watermark+1) → chain(seq), stashing every skipped position.
        var chain = firstChainKey(conv: conv, session: session)
        let received = receivedSeqs[convID] ?? []
        var stashed: [(Int, Data)] = []
        var position = conv.recvSeqWatermark + 1
        while position < seq {
            if pendingChains[convID]?[position] == nil, !received.contains(position) {
                stashed.append((position, chain))
            }
            chain = PairwiseSession.nextChainKey(chain)
            position += 1
        }
        if !stashed.isEmpty { stashChains(convID: convID, stashed) }
        return chain
    }

    private func stashChains(convID: String, _ stashed: [(Int, Data)]) {
        var stash = pendingChains[convID] ?? [:]
        var persisted: [Int: Data] = [:]
        for (seq, chain) in stashed {
            stash[seq] = chain
            persisted[seq] = chain
        }
        if stash.count > maxStashedChains {
            // Keep the highest seqs — the nearest to the watermark are the
            // most likely to arrive late.
            let keep = Set(stash.keys.sorted(by: >).prefix(maxStashedChains))
            let dropped = stash.keys.filter { !keep.contains($0) }
            stash = stash.filter { keep.contains($0.key) }
            for seq in dropped { store.removeGapChain(convID: convID, seq: seq) }
        }
        pendingChains[convID] = stash
        store.saveGapChains(convID: convID, chains: persisted)
    }

    /// Record `seq` as settled (received or given up on) and return the
    /// watermark + chain it should move to: everything from the old watermark
    /// up to `upto` that is no longer missing.
    private func advanceWatermark(conv: Conversation, upto seq: Int, session: PairwiseSession) -> (watermark: Int, chain: Data) {
        let convID = conv.id
        if pendingChains[convID] == nil {
            pendingChains[convID] = store.loadGapChains(convID: convID)
        }
        pendingChains[convID]?.removeValue(forKey: seq)
        store.removeGapChain(convID: convID, seq: seq)
        receivedSeqs[convID, default: []].insert(seq)
        var watermark = conv.recvSeqWatermark
        var chain = conv.recvChain.flatMap { Data(base64Encoded: $0) } ?? session.initialChainKey
        // Walk over every settled position, not just up to `seq`: a late
        // message that fills a gap must also carry the watermark over later
        // messages that already arrived (and over positions given up on).
        let settled = receivedSeqs[convID] ?? []
        while pendingChains[convID]?[watermark + 1] == nil, settled.contains(watermark + 1) {
            // chain stays the root for position 1; every later step is H(chain).
            if watermark >= 1 { chain = PairwiseSession.nextChainKey(chain) }
            watermark += 1
        }
        return (watermark, chain)
    }

    /// Could not decrypt. Ask the relay to redeliver a few times (a missing
    /// piece of key state — an identity handoff in flight — may land), then
    /// give up: record a visible gap, let the watermark move on, ack.
    private func handleUndecryptable(
        _ envelope: Envelope, conv: Conversation, seq: Int,
        session: PairwiseSession, isEndpointUpdate: Bool
    ) async -> Bool {
        // Endpoint updates are static-context: there is nothing to wait for.
        if isEndpointUpdate { return true }
        let attempts = (decryptAttempts[envelope.id] ?? 0) + 1
        guard attempts < Self.maxDecryptAttempts else {
            decryptAttempts[envelope.id] = nil
            cancelRetryFetch(envelope.id)
            store.appendGap(convID: conv.id, seq: seq, ts: Double(envelope.ts ?? nowMs))
            // The position is settled — it will never be retried, so it must
            // not hold the watermark back once a LATER message decrypts. The
            // watermark itself does not move yet: advancing past a seq nothing
            // decrypted could bury the sender's genuine message at that seq.
            pendingChains[conv.id]?.removeValue(forKey: seq)
            store.removeGapChain(convID: conv.id, seq: seq)
            receivedSeqs[conv.id, default: []].insert(seq)
            return true
        }
        // Bounded bookkeeping: entries leave on success or give-up; a flood
        // of unreadable mail must not grow the table without limit.
        if decryptAttempts.count >= 512 {
            decryptAttempts = Dictionary(uniqueKeysWithValues: decryptAttempts.sorted { $0.value < $1.value }.prefix(256).map { ($0.key, $0.value) })
        }
        decryptAttempts[envelope.id] = attempts
        scheduleRetryFetch(envelopeID: envelope.id, attempt: attempts)
        return false
    }

    private func scheduleRetryFetch(envelopeID: String, attempt: Int) {
        guard retryFetchTasks[envelopeID] == nil else { return }
        let delay = decryptRetrySchedule[min(attempt - 1, decryptRetrySchedule.count - 1)]
        retryFetchTasks[envelopeID] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.retryFetchTasks[envelopeID] = nil
            guard self.relayState == .connected else { return }
            try? await self.relayClient?.fetchPage()
        }
    }

    private func cancelRetryFetch(_ envelopeID: String) {
        retryFetchTasks[envelopeID]?.cancel()
        retryFetchTasks[envelopeID] = nil
    }

    private func handleChunk(_ envelope: Envelope) {
        guard let body = envelope.body,
              let chunk = try? JSONDecoder().decode(BlobChunk.self, from: body) else { return }
        ChunkRegistry.shared.add(chunk)
        if ChunkRegistry.shared.assembled(chunk.blobID) != nil {
            Task { await finishChunkedAttachment(blobID: chunk.blobID) }
        }
    }

    /// Chunks of an attachment arrived over the direct link. Once the
    /// announcement is known, verify the assembled ciphertext against it,
    /// decrypt with the content key sealed in the announcement, and cache the
    /// plaintext where `BlobService.fetchAndStore` looks first — so the UI
    /// never touches the relay for an attachment that came this way.
    private func finishChunkedAttachment(blobID: String) async {
        if !blob.downloaded.contains(blobID) {
            guard let message = store.attachmentMessage(blobID: blobID),
                  let meta = message.attachmentMeta,
                  let ciphertext = ChunkRegistry.shared.assembled(blobID) else { return }
            // Group attachments carry a random content key, so the sender's
            // bundle is only needed for legacy pairwise-key attachments.
            let peer = store.memberContact(routingID: message.senderRoutingID)?.identity
            let hex = Data(SHA256.hash(data: ciphertext)).hexString
            guard hex == meta.sha256.lowercased() else {
                blob.markFailed(blobID)
                return
            }
            do {
                let plaintext = try BlobCrypto.decrypt(
                    ciphertext, key: BlobService.contentKey(for: meta, identity: identity, peer: peer)
                )
                try plaintext.write(to: BlobService.localURL(for: blobID), options: .atomic)
                blob.markDownloaded(blobID)
            } catch {
                Logger(subsystem: "app.meshage", category: "send")
                    .error("direct attachment decrypt failed: \(String(describing: error), privacy: .public)")
                blob.markFailed(blobID)
                return
            }
        }
        ChunkRegistry.shared.forget(blobID)
    }

    private func showTyping(_ routingID: String) {
        typingFrom.insert(routingID)
        typingTimers[routingID]?.cancel()
        typingTimers[routingID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            // Re-typing cancels this timer and starts a new one; the cancelled
            // task wakes immediately and must not clear the indicator then.
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.typingFrom.remove(routingID) }
        }
    }

    // MARK: Receipts (PLAN-v5 §6.3)

    /// Route through a relay that may still be connecting (a lazily created
    /// cross-relay client): wait briefly for `.connected` instead of dropping
    /// the frame into a socket that does not exist yet.
    private func routeViaRelay(_ envelope: Envelope, relay: RelayClient, wait: Duration = .seconds(3)) async {
        await routeViaRelay(envelope, relays: [relay], wait: wait)
    }

    /// Route through the first relay in failover order that accepts the frame
    /// (waiting briefly for lazily created cross-relay clients to connect).
    private func routeViaRelay(_ envelope: Envelope, relays: [RelayClient], wait: Duration = .seconds(3)) async {
        guard !relays.isEmpty else { return }
        let deadline = ContinuousClock.now + wait
        for relay in relays where relay.state != .connected {
            relay.connect()
        }
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if relays.contains(where: { $0.state == .connected }) { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        for relay in relays where relay.state == .connected {
            do {
                try await relay.route(envelope)
                return
            } catch {
                continue
            }
        }
    }

    /// One sealed receipt covering many messages: `.receipt` envelope type,
    /// static `receipts/<sender>` context (no seq — never touches the message
    /// ratchet), delivered direct-first or via the contact's relay.
    private func sendReceipt(to contact: Contact, ids: [String], state: ReceiptPayload.State) async {
        let ids = Array(ids.prefix(500))
        guard !ids.isEmpty,
              let peerBundle = contact.identity,
              let session = try? identity.session(with: peerBundle, context: "receipts/\(myRoutingID)") else { return }
        let payload = InnerPayload(receipt: .covering(ids, state: state))
        guard let body = try? session.seal(payload: payload, chainKey: session.initialChainKey) else { return }
        var env = Envelope(
            type: .receipt,
            to: peerBundle.base64,
            conv: store.conversation(peerRoutingID: contact.routingID)?.id,
            sender: identity.bundle.base64,
            body: body
        )
        try? env.sign(with: identity.keystore)
        if await sendDirect(env, contact: contact, waitAck: false).connected { return }
        let relays = relayClients(for: contact)
        guard !relays.isEmpty else { return }
        await routeViaRelay(env, relays: relays)
    }

    /// Incoming `.receipt`: v5 sealed form first, legacy unsealed direct form
    /// second (older peers).
    private func handleReceiptEnvelope(_ envelope: Envelope, senderBundle: IdentityPublicBundle, senderRoutingID: String) async {
        if let body = envelope.body,
           let session = try? identity.session(with: senderBundle, context: "receipts/\(senderRoutingID)"),
           let payload = try? session.openPayload(body, chainKey: session.initialChainKey),
           let receipt = payload.receipt {
            let state: MessageDeliveryState = receipt.state == .read ? .read : .delivered
            store.markMessageStates(messageIDs: receipt.allMessageIDs, state: state)
            // Group copies are named by their per-member envelope id: map each
            // back to the canonical group message and advance it too.
            store.applyGroupReceipts(envelopeIDs: receipt.allMessageIDs, state: state)
            return
        }
        handleReceipt(envelope)
    }

    /// Legacy direct-transport receipt (unsealed JSON body).
    private func handleReceipt(_ envelope: Envelope) {
        guard let body = envelope.body,
              let payload = try? JSONDecoder().decode(ReceiptPayload.self, from: body) else { return }
        let state: MessageDeliveryState = payload.state == .read ? .read : .delivered
        store.markMessageStates(messageIDs: payload.allMessageIDs, state: state)
        store.applyGroupReceipts(envelopeIDs: payload.allMessageIDs, state: state)
    }

    /// Mark a conversation read and send ONE read receipt covering every
    /// message that was still unread — over an open direct link, otherwise
    /// sealed via the relay (relays see only opaque receipts, PLAN-v5 §6.3).
    func markConversationRead(convID: String) {
        store.markRead(convID: convID)
        guard let conv = store.conversation(id: convID) else { return }
        if conv.isGroup {
            // Group threads: mark every unread incoming row read, then send one
            // receipt per sender naming the per-member envelope ids they sent.
            let wire = store.groupIncomingWireIDs(convID: convID)
            guard store.setting(SettingKey.readReceipts) != "0", !wire.isEmpty else { return }
            var bySender: [String: [String]] = [:]
            for entry in wire { bySender[entry.senderRoutingID, default: []].append(entry.wireID) }
            for (sender, ids) in bySender {
                guard let contact = store.memberContact(routingID: sender, in: conv) else { continue }
                Task { await sendReceipt(to: contact, ids: ids, state: .read) }
            }
            return
        }
        guard store.setting(SettingKey.readReceipts) != "0",
              let contact = store.contact(routingID: conv.peerRoutingID),
              !contact.isBlocked else { return }
        let ids = store.markIncomingRead(convID: convID)
        guard !ids.isEmpty else { return }
        Task { await sendReceipt(to: contact, ids: ids, state: .read) }
    }

    /// Typing indicator: over an open direct link, otherwise as a live-only
    /// relay frame (never stored, never pushed). Throttled — the relay meters
    /// ephemeral frames per identity.
    func setTyping(convID: String) {
        guard let conv = store.conversation(id: convID), !conv.isGroup,
              let contact = store.contact(routingID: conv.peerRoutingID),
              let peerBundle = contact.identity,
              !contact.isBlocked else { return }
        let now = Date()
        if let last = lastTypingSent[convID], now.timeIntervalSince(last) < Self.typingThrottle { return }
        lastTypingSent[convID] = now
        var env = Envelope(
            type: .typing,
            to: peerBundle.base64,
            conv: convID,
            sender: identity.bundle.base64
        )
        try? env.sign(with: identity.keystore)
        Task {
            if let transport = directSessions[conv.peerRoutingID]?.transport {
                try? await transport.send(env)
            } else {
                try? await relayClient(for: contact)?.sendEphemeral(env)
            }
        }
    }

    /// Send a signed abuse report to our relay operator naming `routingID` and
    /// the envelope ids of their recent messages (no message content). Returns
    /// whether the frame was handed to a connected relay.
    @discardableResult
    func reportAbuse(routingID: String, reason: String? = nil) async -> Bool {
        guard let relay = relayClient else { return false }
        if relay.state != .connected {
            relay.connect()
            for _ in 0..<12 {
                if relay.state == .connected { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard relay.state == .connected else { return false }
        var ids: [String] = []
        if let conv = store.conversation(peerRoutingID: routingID) {
            ids = store.messages(in: conv.id)
                .filter { !$0.isOutgoing && $0.kind != .system && $0.kind != .gap }
                .suffix(50)
                .map { $0.wireID ?? $0.id }
        }
        do {
            try await relay.sendReport(RelayReportRequest(accused: routingID, messageIDs: ids, reason: reason ?? "abuse"))
            return true
        } catch {
            return false
        }
    }

    // MARK: Blocking

    /// Block or unblock a contact. Blocking also tells OUR relay to drop this
    /// sender's mail at the door (they still get a normal durable
    /// confirmation, so they cannot learn they are blocked).
    func setBlocked(_ blocked: Bool, routingID: String) {
        store.setBlocked(routingID: routingID, blocked: blocked)
        if blocked {
            dropDirectSession(routingID)
            declineRequests(from: routingID)
        }
        guard let relay = relayClient else { return }
        Task {
            if blocked {
                try? await relay.sendBlock([routingID])
            } else {
                try? await relay.sendUnblock([routingID])
            }
        }
    }

    // MARK: Endpoint hints

    /// Publish fresh endpoints to every contact (endpoint churn, PLAN §3).
    /// Endpoint envelopes use the dedicated static context — they carry no seq
    /// and must never consume message-ratchet positions.
    func publishEndpoints(_ endpoints: [Endpoint]) async {
        for contact in store.contacts where !contact.isBlocked {
            guard let peerBundle = contact.identity,
                  let session = try? identity.session(with: peerBundle, context: "endpoints/\(myRoutingID)"),
                  let body = try? session.seal(payload: InnerPayload(endpoints: endpoints), chainKey: session.initialChainKey) else { continue }
            var env = Envelope(
                type: .endpoints,
                to: peerBundle.base64,
                conv: store.conversation(peerRoutingID: contact.routingID)?.id,
                sender: identity.bundle.base64,
                body: body
            )
            try? env.sign(with: identity.keystore)
            if await sendDirect(env, contact: contact, waitAck: false).connected { continue }
            let relays = relayClients(for: contact)
            guard !relays.isEmpty else { continue }
            await routeViaRelay(env, relays: relays, wait: .seconds(1))
        }
    }

    // MARK: Groups (M4 — fan-out over pairwise ratchets)

    /// Create a fan-out group with the chosen contacts (creator included;
    /// total capped at `GroupLimits.maxMembers`). The membership state is
    /// sealed pairwise to every member over the existing 1:1 ratchets.
    /// Returns the new group conversation id.
    @discardableResult
    func createGroup(name: String, memberRoutingIDs: [String]) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var seen = Set<String>()
        let contacts: [Contact] = memberRoutingIDs.compactMap { id in
            guard id != myRoutingID, seen.insert(id).inserted,
                  let contact = store.contact(routingID: id), !contact.isBlocked else { return nil }
            return contact
        }
        let capped = Array(contacts.prefix(GroupLimits.maxMembers - 1))
        guard !capped.isEmpty else { return nil }

        let myAlias = identity.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let me = GroupMember(
            routingID: myRoutingID,
            alias: myAlias.isEmpty ? "Me" : myAlias,
            bundle: identity.bundle.base64,
            relay: homeRelayURL
        )
        let members: [GroupMember] = [me] + capped.map { contact in
            GroupMember(
                routingID: contact.routingID,
                alias: contact.displayName,
                bundle: contact.bundle,
                relay: contact.relayURL
            )
        }
        guard let conv = store.createGroup(name: trimmed, members: members), let groupID = conv.groupID else { return nil }
        let info = GroupInfoPayload(
            id: groupID,
            revision: conv.groupRevision,
            name: conv.title,
            members: members.map { .init(alias: $0.alias, pub: $0.bundle, relay: $0.relay) }
        )
        store.appendSystem(
            convID: conv.id, id: "group-created-\(UUID().uuidString)",
            text: "You created “\(conv.title)”", incoming: false,
            ts: Date().timeIntervalSince1970 * 1000
        )
        await sendGroupInfo(info, to: capped)
        return conv.id
    }

    /// Rename a group: bump the revision locally and fan the new state out to
    /// every other member. Any member may rename (revisions are monotonic).
    func renameGroup(convID: String, name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let conv = store.conversation(id: convID), conv.isGroup,
              let groupID = conv.groupID else { return }
        let revision = conv.groupRevision + 1
        let info = GroupInfoPayload(
            id: groupID,
            revision: revision,
            name: String(trimmed.prefix(64)),
            members: conv.groupMembers.map { .init(alias: $0.alias, pub: $0.bundle, relay: $0.relay) }
        )
        guard let applied = store.applyGroupInfo(
            info, senderRoutingID: myRoutingID, ts: Date().timeIntervalSince1970 * 1000
        ), applied.changed else { return }
        store.appendSystem(
            convID: convID, id: "group-rename-\(UUID().uuidString)",
            text: "You renamed the group to “\(applied.conversation.title)”", incoming: false,
            ts: Date().timeIntervalSince1970 * 1000
        )
        let others = applied.conversation.groupMembers
            .filter { $0.routingID != myRoutingID }
            .compactMap { store.memberContact(routingID: $0.routingID, in: applied.conversation) }
        await sendGroupInfo(info, to: others)
    }

    /// Leave a group on this device (history and thread are removed locally).
    func leaveGroup(convID: String) {
        store.leaveGroup(convID: convID)
    }

    /// Fan `group-info` out pairwise: each recipient gets it as a control
    /// payload on their existing 1:1 ratchet (or hidden ratchet row).
    private func sendGroupInfo(_ info: GroupInfoPayload, to contacts: [Contact]) async {
        let payload = InnerPayload(group: info)
        for contact in contacts {
            let memberConv = store.conversation(peerRoutingID: contact.routingID)
                ?? store.ensureRatchetConversation(peerRoutingID: contact.routingID)
            guard let memberConv else { continue }
            await sendControl(payload, convID: memberConv.id, contactOverride: contact)
        }
    }

    /// Seal one group payload for every member (except self) over each
    /// member's own pairwise ratchet. Advances nothing in the DB — the caller
    /// commits the returned drafts with the message in one transaction.
    private func sealGroupEnvelopes(
        _ payload: InnerPayload, conv: Conversation, ts: Int
    ) -> [(envelope: Envelope, contact: Contact, draft: GroupFanoutDraft)] {
        guard let groupID = conv.groupID, !groupID.isEmpty else { return [] }
        var out: [(envelope: Envelope, contact: Contact, draft: GroupFanoutDraft)] = []
        for member in conv.groupMembers where member.routingID != myRoutingID {
            guard let bundle = member.identity,
                  let contact = store.memberContact(routingID: member.routingID, in: conv),
                  let memberConv = store.ensureRatchetConversation(peerRoutingID: member.routingID),
                  let (seq, previousChain) = store.reserveOutgoing(convID: memberConv.id) else { continue }
            guard let session = try? identity.session(with: bundle, context: myRoutingID) else {
                store.releaseOutgoing(convID: memberConv.id, previousChain: previousChain)
                continue
            }
            let chainKey = previousChain.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
            var envelope = Envelope(
                type: .msg,
                to: bundle.base64,
                conv: groupID,
                seq: seq,
                ts: ts,
                sender: identity.bundle.base64
            )
            let bindsHeader = contact.capabilities.supports(Capability.aadBody)
            let aad = bindsHeader ? (try? envelope.headerBytes()) : nil
            guard let body = try? session.seal(payload: payload, chainKey: chainKey, aad: aad) else {
                store.releaseOutgoing(convID: memberConv.id, previousChain: previousChain)
                continue
            }
            envelope.body = body
            do {
                try envelope.sign(with: identity.keystore)
            } catch {
                store.releaseOutgoing(convID: memberConv.id, previousChain: previousChain)
                continue
            }
            envelope.push = pushPreview(
                for: payload, envelopeID: envelope.id, convID: conv.id,
                peer: bundle, previewConv: groupID
            )
            guard let data = try? envelope.encoded() else {
                store.releaseOutgoing(convID: memberConv.id, previousChain: previousChain)
                continue
            }
            let draft = GroupFanoutDraft(
                envelopeID: envelope.id,
                memberRoutingID: member.routingID,
                memberConvID: memberConv.id,
                seq: seq,
                nextChain: chainKey.base64EncodedString(),
                envelopeData: data
            )
            out.append((envelope, contact, draft))
        }
        return out
    }

    /// Send a group message/attachment: one sealed copy per member, one row in
    /// the group thread (id = canonical `groupMessageID` shared by all copies).
    @discardableResult
    private func sendGroupPayload(
        _ payload: InnerPayload, kind: Message.Kind, convID: String,
        text: String?, attachmentJSON: String?,
        replacingPlaceholder placeholderID: String? = nil
    ) async -> SentVia {
        guard let conv = store.conversation(id: convID), conv.isGroup, let groupID = conv.groupID else {
            return .queued
        }
        let canonicalID = payload.groupMessageID ?? UUID().uuidString.lowercased()
        var stamped = payload
        stamped.groupID = groupID
        stamped.groupMessageID = canonicalID
        let ts = nowMs
        let sealed = sealGroupEnvelopes(stamped, conv: conv, ts: ts)
        guard !sealed.isEmpty else {
            if let placeholderID { store.markMessageState(messageID: placeholderID, state: .failed) }
            return .queued
        }
        let message = Message(
            id: canonicalID,
            conv: convID,
            senderRoutingID: myRoutingID,
            seq: 0,
            ts: Double(ts),
            kind: kind,
            text: text,
            attachmentJSON: attachmentJSON,
            callJSON: nil,
            direction: "out",
            state: MessageDeliveryState.sending.rawValue,
            receivedAt: Date().timeIntervalSince1970,
            replyTo: stamped.replyTo
        )
        store.commitGroupFanout(
            convID: convID, message: message, drafts: sealed.map(\.draft),
            replacingPlaceholder: placeholderID
        )
        Haptics.messageSent()
        var viaRelay = false
        for item in sealed {
            let via = await dispatch(item.envelope, contact: item.contact)
            if via == .relay { viaRelay = true }
        }
        return viaRelay ? .relay : .queued
    }

    /// Fan a control payload (reaction, edit, delete, timer change) out to
    /// every member; no local bubble row, but the ratchet steps and outbox
    /// rows are persisted like any message.
    @discardableResult
    private func sendGroupControl(_ payload: InnerPayload, convID: String) async -> Bool {
        guard let conv = store.conversation(id: convID), conv.isGroup, let groupID = conv.groupID else { return false }
        var stamped = payload
        stamped.groupID = groupID
        let sealed = sealGroupEnvelopes(stamped, conv: conv, ts: nowMs)
        guard !sealed.isEmpty else { return false }
        store.commitGroupControlFanout(convID: convID, drafts: sealed.map(\.draft))
        for item in sealed {
            _ = await dispatch(item.envelope, contact: item.contact)
        }
        return true
    }

    /// Group attachment: encrypt once under a fresh random content key, upload
    /// the ciphertext to every distinct relay the members use (so each member
    /// can fetch from their own home relay), then announce the metadata with
    /// the key sealed inside every member's copy.
    private func sendGroupAttachment(
        convID: String, data: Data, name: String, mimeType: String,
        caption: String?, durationMs: Int?, replyTo: String?
    ) async {
        guard let conv = store.conversation(id: convID), conv.isGroup else { return }
        let blobID = UUID().uuidString.lowercased()
        let now = Date().timeIntervalSince1970
        let placeholderID = "att-\(blobID)"
        let captionText = (caption?.isEmpty == false) ? caption : nil

        let meta: AttachmentMeta
        let ciphertext: Data
        do {
            let contentKey = BlobCrypto.randomContentKey()
            ciphertext = try BlobCrypto.encrypt(data, key: contentKey)
            meta = AttachmentMeta(
                blobID: blobID,
                name: name,
                mimeType: mimeType,
                size: data.count,
                sha256: Data(SHA256.hash(data: ciphertext)).hexString,
                key: BlobCrypto.base64(contentKey),
                durationMs: durationMs
            )
        } catch {
            Logger(subsystem: "app.meshage", category: "send")
                .error("group attachment encryption failed: \(String(describing: error), privacy: .public)")
            Haptics.error()
            return
        }
        let attachmentJSON = (try? JSONEncoder().encode(meta)).flatMap { String(data: $0, encoding: .utf8) }
        store.commitAttachmentPlaceholder(
            convID: convID,
            message: Message(
                id: placeholderID,
                conv: convID,
                senderRoutingID: myRoutingID,
                seq: 0,
                ts: now * 1000,
                kind: .attachment,
                text: captionText,
                attachmentJSON: attachmentJSON,
                callJSON: nil,
                direction: "out",
                state: MessageDeliveryState.sending.rawValue,
                receivedAt: now,
                replyTo: replyTo
            )
        )

        // Upload once per distinct relay among the members (recipient on that
        // relay for content-bound auth). Any success is enough for that
        // relay's members to fetch.
        var uploadedRelays = Set<String>()
        var anyUpload = false
        for member in conv.groupMembers where member.routingID != myRoutingID {
            guard let bundle = member.identity,
                  let contact = store.memberContact(routingID: member.routingID, in: conv),
                  let relay = relayClient(for: contact) else { continue }
            let key = relay.baseURL.absoluteString
            guard uploadedRelays.insert(key).inserted else { continue }
            do {
                try await blob.upload(
                    ciphertext, blobID: blobID, relay: relay,
                    recipient: bundle, progressKey: placeholderID
                )
                anyUpload = true
            } catch {
                Logger(subsystem: "app.meshage", category: "send")
                    .error("group blob upload failed on \(key, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        guard anyUpload else {
            store.markMessageState(messageID: placeholderID, state: .failed)
            Haptics.error()
            return
        }
        cacheSentAttachment(data, blobID: blobID)
        var payload = InnerPayload(attachment: meta)
        payload.replyTo = replyTo
        if let caption, !caption.isEmpty { payload.text = caption }
        await sendGroupPayload(
            payload, kind: .attachment, convID: convID,
            text: captionText, attachmentJSON: attachmentJSON,
            replacingPlaceholder: placeholderID
        )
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

    /// Drop a finished attachment's assembly once it is safely cached.
    func forget(_ blobID: String) {
        lock.lock(); defer { lock.unlock() }
        assemblers[blobID] = nil
    }
}
