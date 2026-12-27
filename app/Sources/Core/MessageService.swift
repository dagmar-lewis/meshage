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
    /// A new device asking this (primary) device to be linked; shown for
    /// approval in the UI. Nil when nothing is pending.
    @Published var pendingDeviceLinkRequest: PendingDeviceLinkRequest?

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

    /// This device's own routing ID (the key its envelopes are signed with
    /// and pairwise ratchet contexts are derived from). Equals the account
    /// routing ID on the primary device; differs on a linked companion device.
    private var myDeviceRoutingID: String { identity.routingID }
    /// The account (primary) routing ID — what contacts know as "us" and what
    /// conversation rows are keyed by.
    private var myAccountRoutingID: String { identity.accountRoutingID }
    /// Back-compat alias used by legacy single-device paths: the device
    /// routing ID (ratchet contexts / envelope sender).
    private var myRoutingID: String { identity.routingID }

    /// All devices of our own account (primary + linked), from settings.
    func ownDevices() -> [AccountDevice] { store.accountDevices() }

    /// Our other devices (excluding this one) — self-sync copy targets.
    func ownOtherDevices() -> [AccountDevice] {
        ownDevices().filter { $0.routingID != myDeviceRoutingID && $0.identity != nil }
    }

    /// Relay URLs of our account, primary first (for routing self-sync copies
    /// and for bootstrapping a new linked device).
    private func accountRelayURLs() -> [String] {
        var out: [String] = []
        if let home = homeRelayURL { out.append(home) }
        for backup in Self.backupRelayURLs(store: store) where !out.contains(backup) {
            out.append(backup)
        }
        return out
    }

    /// True when 1:1 sends to `contact` must fan out to multiple devices
    /// (the contact has linked devices, this device is linked, or we have
    /// linked devices that need self-sync copies).
    private func needsDeviceFanout(_ contact: Contact) -> Bool {
        !contact.linkedDevices.isEmpty || identity.isLinkedDevice || !ownOtherDevices().isEmpty
    }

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
        if let conv = store.conversation(id: convID) {
            if conv.isGroup {
                var payload = InnerPayload(text: text)
                payload.replyTo = replyTo
                await sendGroupPayload(payload, kind: .text, convID: convID, text: text, attachmentJSON: nil)
                return
            }
            if let contact = store.contact(routingID: conv.peerRoutingID), needsDeviceFanout(contact) {
                var payload = InnerPayload(text: text)
                payload.replyTo = replyTo
                await sendPayloadFanout(payload, kind: .text, convID: convID, text: text, attachmentJSON: nil)
                return
            }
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
        if needsDeviceFanout(contact) {
            await sendAttachmentFanout(
                convID: convID, contact: contact, data: data, name: name,
                mimeType: mimeType, caption: caption, durationMs: durationMs, replyTo: replyTo
            )
            return
        }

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
                senderRoutingID: myAccountRoutingID,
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
            senderRoutingID: myAccountRoutingID,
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
        if let conv = store.conversation(id: convID), !conv.isGroup {
            let contact = contactOverride ?? store.contact(routingID: conv.peerRoutingID)
            if let contact, needsDeviceFanout(contact) {
                await sendControlFanout(payload, convID: convID, contact: contact)
                return nil
            }
        }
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
        // Apply locally right away too, so our own reaction shows instantly
        // (our reactions are attributed to the account identity, not device).
        store.setReaction(messageID: messageID, senderRoutingID: myAccountRoutingID, emoji: emoji, ts: Double(nowMs))
        if store.conversation(id: convID)?.isGroup == true {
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
            conv: previewConv ?? myAccountRoutingID, kind: kind, text: payload.text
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

    /// A sender (envelope signer) resolved to the account identity contacts
    /// know. `deviceRoutingID` is the actual sending device; `accountRoutingID`
    /// is the primary account (equal for primary devices; differs for linked
    /// devices and own-device self-sync copies).
    private struct ResolvedSender {
        let deviceRoutingID: String
        let accountRoutingID: String
        let bundle: IdentityPublicBundle
        /// Primary contact record (for primary senders), synthesized device
        /// contact (for a contact's linked device), or nil (group member
        /// device / own device).
        let contact: Contact?
        let isOwnDevice: Bool
    }

    /// Resolve an envelope signer device to its account identity.
    private func resolveSender(deviceRoutingID: String, bundle: IdentityPublicBundle) -> ResolvedSender? {
        if deviceRoutingID == myDeviceRoutingID || ownDevices().contains(where: { $0.routingID == deviceRoutingID }) {
            return ResolvedSender(
                deviceRoutingID: deviceRoutingID,
                accountRoutingID: myAccountRoutingID,
                bundle: bundle,
                contact: nil,
                isOwnDevice: true
            )
        }
        if let contact = store.contact(routingID: deviceRoutingID) {
            return ResolvedSender(
                deviceRoutingID: deviceRoutingID,
                accountRoutingID: contact.routingID,
                bundle: bundle,
                contact: contact,
                isOwnDevice: false
            )
        }
        if let owner = store.contactOwningDevice(deviceRoutingID: deviceRoutingID),
           let deviceContact = store.deviceContact(deviceRoutingID: deviceRoutingID) {
            return ResolvedSender(
                deviceRoutingID: deviceRoutingID,
                accountRoutingID: owner.routingID,
                bundle: bundle,
                contact: deviceContact,
                isOwnDevice: false
            )
        }
        // Primary identity of a group member who is not in the contact list.
        if store.memberContact(routingID: deviceRoutingID) != nil {
            return ResolvedSender(
                deviceRoutingID: deviceRoutingID,
                accountRoutingID: deviceRoutingID,
                bundle: bundle,
                contact: nil,
                isOwnDevice: false
            )
        }
        if let (_, member) = store.groupMemberOwningDevice(deviceRoutingID: deviceRoutingID) {
            return ResolvedSender(
                deviceRoutingID: deviceRoutingID,
                accountRoutingID: member.routingID,
                bundle: bundle,
                contact: nil,
                isOwnDevice: false
            )
        }
        return nil
    }

    /// Contact record addressed for receipts to `sender`'s device (a contact's
    /// primary or linked device, a group member's device).
    private func receiptContact(for sender: ResolvedSender) -> Contact? {
        if let contact = sender.contact { return contact }
        if sender.isOwnDevice { return nil }
        let base = store.memberContact(routingID: sender.accountRoutingID)
        if sender.deviceRoutingID == sender.accountRoutingID { return base }
        guard let base else { return nil }
        return Contact(
            routingID: sender.deviceRoutingID,
            bundle: sender.bundle.base64,
            alias: base.alias,
            relayURL: base.relayURL,
            endpointsJSON: "[]",
            tailscaleInvite: nil,
            isBlocked: base.isBlocked,
            addedAt: base.addedAt,
            capsJSON: base.capsJSON,
            relayURLsJSON: base.relayURLsJSON
        )
    }

    /// Receipt contact for a raw device routing id (used when sending read
    /// receipts grouped by the device that sent each message).
    private func receiptContact(deviceRoutingID: String, accountRoutingID: String? = nil) -> Contact? {
        if let contact = store.contact(routingID: deviceRoutingID) { return contact }
        if let device = store.deviceContact(deviceRoutingID: deviceRoutingID) { return device }
        if let account = accountRoutingID, account != deviceRoutingID,
           let member = store.memberContact(routingID: account) {
            return Contact(
                routingID: deviceRoutingID,
                bundle: member.bundle,
                alias: member.alias,
                relayURL: member.relayURL,
                endpointsJSON: "[]",
                tailscaleInvite: nil,
                isBlocked: member.isBlocked,
                addedAt: member.addedAt,
                capsJSON: member.capsJSON,
                relayURLsJSON: member.relayURLsJSON
            )
        }
        if let (_, member) = store.groupMemberOwningDevice(deviceRoutingID: deviceRoutingID),
           let delegation = member.deviceDelegations.first(where: { $0.deviceRoutingID == deviceRoutingID }) {
            return Contact(
                routingID: deviceRoutingID,
                bundle: delegation.device,
                alias: member.alias,
                relayURL: member.relay,
                endpointsJSON: "[]",
                tailscaleInvite: nil,
                isBlocked: false,
                addedAt: 0
            )
        }
        return store.memberContact(routingID: deviceRoutingID)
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
        let resolved = resolveSender(deviceRoutingID: senderRoutingID, bundle: senderBundle)

        switch envelope.type {
        case .msg:
            let handled: Bool
            if let resolved {
                if resolved.isOwnDevice {
                    // Self-sync copy from our own linked device (or a control
                    // payload the primary sent to this device). Rides a hidden
                    // ratchet row keyed by that device's routing id.
                    _ = store.ensureRatchetConversation(peerRoutingID: senderRoutingID)
                    handled = await handleContentEnvelope(envelope, sender: resolved)
                } else if let contact = resolved.contact, contact.isBlocked {
                    // Blocked senders (or blocked contacts' linked devices) get
                    // no storage, no surface; ack over the relay so the copy
                    // stops coming back.
                    if case .relay = via {
                        try? await relayClient?.sendRelayAck([envelope.id])
                    }
                    return
                } else {
                    // Primary contact (visible 1:1 conv doubles as its ratchet
                    // row) or a linked device / group-member device (hidden
                    // ratchet row keyed by that device's routing id).
                    _ = store.ensureRatchetConversation(peerRoutingID: senderRoutingID)
                    handled = await handleContentEnvelope(envelope, sender: resolved)
                }
            } else {
                handled = await handleUnknownSender(envelope, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
            }
            // 3. Ack only after the local commit decision is made — an
            //    unacked envelope is redelivered by the next fetch, a
            //    prematurely acked one is gone forever (PLAN-v5 §4.2/R8).
            if handled { await ackConsumed(envelope, via: via) }
        case .endpoints:
            guard let resolved, !resolved.isOwnDevice, let contact = resolved.contact, !contact.isBlocked else { return }
            if await handleContentEnvelope(envelope, sender: resolved) {
                await ackConsumed(envelope, via: via)
            }
        case .call:
            if let resolved, !resolved.isOwnDevice, resolved.contact?.isBlocked != true {
                await handleCallEnvelope(envelope, senderBundle: senderBundle, senderRoutingID: resolved.accountRoutingID)
            }
            // Call signaling is ephemeral and has no redelivery value (a
            // dropped offer is stale anyway) — ack or the inbox would keep it
            // queued and re-stream it on every reconnect forever.
            await ackConsumed(envelope, via: via)
        case .ack:
            handleDirectAck(envelope)
        case .receipt:
            if let resolved {
                await handleReceiptEnvelope(
                    envelope, senderBundle: senderBundle,
                    senderRoutingID: senderRoutingID, isOwnDevice: resolved.isOwnDevice
                )
            }
            await ackConsumed(envelope, via: via)
        case .typing:
            if let resolved, !resolved.isOwnDevice, resolved.contact?.isBlocked != true {
                showTyping(resolved.accountRoutingID)
            }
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
              let session = try? identity.session(with: senderBundle, context: senderRoutingID),
              let payload = try? session.openPayload(body, chainKey: session.initialChainKey, aad: try? envelope.headerBytes()) else {
            return true
        }
        // Device linking (multi-device): a new device asks the primary to
        // authorize it; the primary answers with a `welcome` the new device
        // accepts while it has a pending outgoing link request.
        if payload.kind == .deviceLinkRequest, let request = payload.deviceLinkRequest {
            await handleDeviceLinkRequest(request, senderBundle: senderBundle, senderRoutingID: senderRoutingID)
            return true
        }
        if payload.kind == .deviceLink, let link = payload.deviceLink, link.action == .welcome {
            await handleDeviceLinkWelcome(
                link, senderBundle: senderBundle, senderRoutingID: senderRoutingID, envelope: envelope
            )
            return true
        }
        // A linked device proves itself on its payloads: if the delegation
        // verifies against a known contact's (or our own) primary identity,
        // register the device and replay the envelope through the normal path.
        if let delegation = payload.deviceDelegation, delegation.verify(),
           delegation.deviceRoutingID == senderRoutingID,
           delegation.primaryBundle != nil {
            let primaryID = delegation.primaryRoutingID
            if primaryID == myAccountRoutingID {
                store.addAccountDevice(AccountDevice(
                    routingID: senderRoutingID, bundle: senderBundle.base64,
                    label: delegation.label, delegation: delegation, isPrimary: false
                ))
                await handleIncoming(envelope, via: .replay)
                return true
            }
            if store.contact(routingID: primaryID) != nil {
                store.upsertLinkedDevice(
                    LinkedDevice(routingID: senderRoutingID, bundle: senderBundle.base64, label: delegation.label, delegation: delegation),
                    forContact: primaryID
                )
                await handleIncoming(envelope, via: .replay)
                return true
            }
            return true
        }
        // Regular first contact: only the opening line of a thread starts a
        // message request, and only content kinds are worth staging.
        guard envelope.seq == 1 || envelope.seq == nil,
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
        await syncContactsToOwnDevices()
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
        sender: ResolvedSender
    ) async -> Bool {
        // Ratchet state lives on the pairwise row keyed by the sending
        // **device**: the visible 1:1 conv for primary contacts, a hidden row
        // for linked devices, group-member devices and our own devices.
        guard let conv = store.conversation(peerRoutingID: sender.deviceRoutingID)
                ?? store.ensureRatchetConversation(peerRoutingID: sender.deviceRoutingID) else { return true }
        let senderRoutingID = sender.deviceRoutingID
        let senderAccountRoutingID = sender.accountRoutingID
        let senderBundle = sender.bundle

        // Dedupe (id) — relays may redeliver; control payloads have no row.
        guard store.message(id: envelope.id) == nil else { return true }
        let incomingSeq = envelope.seq ?? (conv.recvSeqWatermark + 1)
        let isEndpointUpdate = envelope.type == .endpoints

        guard let body = envelope.body else { return true }
        // Message bodies ride the per-direction hash ratchet (context = sender
        // device routing ID); endpoint updates use a separate static context so
        // they never consume ratchet positions.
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
        if PairwiseSession.isBoundBody(body), !sender.isOwnDevice {
            store.addCapability(Capability.aadBody, to: senderAccountRoutingID)
        }

        let now = Date().timeIntervalSince1970
        let eventTs = Double(envelope.ts ?? nowMs)

        // A linked device proves itself on every payload: register it when
        // the `device-link` announcement hasn't landed (or we're a fresh
        // device that hasn't seen it yet).
        if let delegation = payload.deviceDelegation, delegation.verify(),
           delegation.deviceRoutingID == senderRoutingID,
           delegation.primaryRoutingID == senderAccountRoutingID {
            if sender.isOwnDevice {
                if !ownDevices().contains(where: { $0.routingID == senderRoutingID }) {
                    store.addAccountDevice(AccountDevice(
                        routingID: senderRoutingID, bundle: senderBundle.base64,
                        label: delegation.label, delegation: delegation, isPrimary: false
                    ))
                }
            } else if store.contact(routingID: senderAccountRoutingID) != nil {
                store.upsertLinkedDevice(
                    LinkedDevice(routingID: senderRoutingID, bundle: senderBundle.base64, label: delegation.label, delegation: delegation),
                    forContact: senderAccountRoutingID
                )
            }
        }

        // Advance the watermark over every position now known. A late gap
        // message never moves the watermark past a still-missing position
        // (PLAN-v5 R10). Persisted either on its own (control-only branches)
        // or together with the message row in one transaction below.
        var newWatermark = conv.recvSeqWatermark
        var newChain: Data?
        if !isEndpointUpdate {
            let advanced = advanceWatermark(conv: conv, upto: incomingSeq, session: session)
            newWatermark = advanced.watermark
            newChain = advanced.chain
        }

        // MARK: Control-only payloads (no bubble of their own)

        if payload.kind == .groupInfo, let info = payload.group {
            await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
            if let applied = store.applyGroupInfo(info, senderRoutingID: senderAccountRoutingID, ts: eventTs) {
                // A member's linked devices travel in group-info: remember
                // them on matching contacts so 1:1 fan-out reaches them too.
                for member in info.members {
                    for delegation in member.devices ?? [] where delegation.verify()
                        && delegation.primaryRoutingID == member.routingID {
                        store.upsertLinkedDevice(
                            LinkedDevice(routingID: delegation.deviceRoutingID, bundle: delegation.device, label: delegation.label, delegation: delegation),
                            forContact: member.routingID
                        )
                    }
                }
                let senderName = store.memberAlias(routingID: senderAccountRoutingID, in: applied.conversation)
                if applied.created {
                    store.appendSystem(
                        convID: applied.conversation.id, id: "group-add-\(envelope.id)",
                        text: sender.isOwnDevice
                            ? "Group “\(applied.conversation.title)” synced to this device"
                            : "\(senderName) added you to “\(applied.conversation.title)”",
                        incoming: !sender.isOwnDevice, ts: eventTs
                    )
                } else if applied.changed {
                    store.appendSystem(
                        convID: applied.conversation.id, id: "group-update-\(envelope.id)",
                        text: sender.isOwnDevice ? "You updated the group" : "\(senderName) updated the group",
                        incoming: !sender.isOwnDevice, ts: eventTs
                    )
                }
            }
            return true
        }

        if payload.kind == .deviceLink, let link = payload.deviceLink {
            await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
            await handleDeviceLinkPayload(link, sender: sender)
            return true
        }

        if payload.kind == .contactSync {
            await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
            if sender.isOwnDevice {
                store.applySyncedContacts(payload.contacts ?? [])
            }
            return true
        }

        // History backfill for a newly linked device: import the batch into
        // the matching conversation (peer account id for 1:1, group id for
        // groups). Only accepted from our own device.
        if payload.kind == .historySync, let history = payload.history {
            await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
            if sender.isOwnDevice {
                if let groupID = history.groupID, !groupID.isEmpty {
                    if let groupConv = store.groupConversation(groupID: groupID) {
                        _ = store.importSyncedHistory(convID: groupConv.id, messages: history.messages)
                    }
                } else if let peer = history.peer, let peerConv = store.conversation(peerRoutingID: peer) {
                    _ = store.importSyncedHistory(convID: peerConv.id, messages: history.messages)
                }
            }
            return true
        }

        if payload.kind == .deviceLinkRequest {
            // Only handled from unknown senders (before a contact exists).
            await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
            return true
        }

        // MARK: Where does this payload land?

        // - Group-scoped payloads (payload.groupID) → the group conversation.
        // - Self-sync copies from our own linked device → the conversation
        //   named by payload.syncPeer (1:1) or payload.groupID (group), stored
        //   as outgoing.
        // - Everything else → the 1:1 conversation with the sender's account.
        var targetConv = conv
        var wireID: String? = nil
        var rowID = envelope.id
        let sharedID = payload.groupMessageID
        let isOwnSync = sender.isOwnDevice

        if let groupID = payload.groupID, !groupID.isEmpty {
            guard let groupConv = store.groupConversation(groupID: groupID) else {
                // Group state hasn't reached us (missed group-info): consume the
                // envelope so the relay stops redelivering it.
                await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
                return true
            }
            targetConv = groupConv
            if let sharedID { rowID = sharedID; wireID = envelope.id }
            if store.message(id: rowID) != nil {
                await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
                return true
            }
        } else if isOwnSync {
            guard let peer = payload.syncPeer, let peerConv = store.conversation(peerRoutingID: peer) else {
                await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
                return true
            }
            targetConv = peerConv
            if let sharedID { rowID = sharedID; wireID = envelope.id }
            if store.message(id: rowID) != nil {
                await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
                return true
            }
        } else {
            guard let peerConv = store.conversation(peerRoutingID: senderAccountRoutingID) else {
                await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
                return true
            }
            targetConv = peerConv
            if let sharedID { rowID = sharedID; wireID = envelope.id }
            if store.message(id: rowID) != nil {
                await persistRatchetAdvance(conv: conv, newWatermark: newWatermark, newChain: newChain)
                return true
            }
        }

        // Text, attachments and kinds this build cannot name get a row;
        // control payloads (reaction, edit, delete, …) only move the ratchet.
        let visible = messageKind(for: payload) != .system || !payload.kind.isKnown
        let rowSenderAccount = isOwnSync ? myAccountRoutingID : senderAccountRoutingID
        let message: Message? = visible ? Message(
            id: rowID,
            conv: targetConv.id,
            senderRoutingID: rowSenderAccount,
            seq: incomingSeq,
            ts: eventTs,
            kind: messageKind(for: payload),
            text: payloadText(payload),
            attachmentJSON: payload.attachment.flatMap {
                (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) }
            },
            callJSON: nil,
            direction: isOwnSync ? "out" : "in",
            state: isOwnSync ? MessageDeliveryState.sent.rawValue : "delivered",
            receivedAt: now,
            replyTo: payload.replyTo,
            wireID: wireID,
            senderDeviceRoutingID: senderRoutingID
        ) : nil
        let bumpsUnread = !isOwnSync && (payload.kind == .text || payload.kind == .attachmentMeta)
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
        // content only; control payloads, endpoint updates and self-sync
        // copies don't receipt. Address it to the sending device (a linked
        // device gets its own receipt for its own envelope id).
        if bumpsUnread, !isEndpointUpdate, let receiptTo = receiptContact(for: sender) {
            Task { await sendReceipt(to: receiptTo, ids: [envelope.id], state: .delivered) }
        }

        switch payload.kind {
        case .endpointUpdate:
            if let endpoints = payload.endpoints, !isOwnSync {
                store.updateEndpoints(routingID: senderAccountRoutingID, endpoints: endpoints, replace: false)
            }
        case .reaction:
            if let reaction = payload.reaction {
                store.setReaction(messageID: reaction.messageID, senderRoutingID: rowSenderAccount, emoji: reaction.emoji, ts: Double(envelope.ts ?? 0))
            }
        case .delete:
            // Only the author may withdraw a message.
            if let target = payload.delete?.messageID, let row = store.message(id: target),
               row.conv == targetConv.id, row.senderRoutingID == rowSenderAccount {
                store.applyRemoteDelete(messageID: target, at: eventTs)
            }
        case .edit:
            if let edit = payload.edit, let row = store.message(id: edit.messageID),
               row.conv == targetConv.id, row.senderRoutingID == rowSenderAccount {
                store.applyEdit(messageID: edit.messageID, newText: edit.text, editedAt: eventTs)
            }
        case .disappear:
            if let timer = payload.disappear {
                store.setDisappearSeconds(convID: targetConv.id, seconds: timer.seconds)
                store.appendSystem(
                    convID: targetConv.id, id: "disappear-\(envelope.id)",
                    text: Self.disappearNotice(timer.seconds, byMe: isOwnSync),
                    incoming: !isOwnSync, ts: eventTs
                )
            }
        case .identityHandoff:
            // Identity moves are primary-level; a linked device's copy is not
            // a new successor announcement.
            if let handoff = payload.handoff, !sender.isOwnDevice,
               sender.deviceRoutingID == sender.accountRoutingID {
                applyHandoff(handoff, convID: conv.id, senderRoutingID: senderAccountRoutingID, ts: eventTs)
            }
        case .profile:
            if let profile = payload.profile, !isOwnSync {
                store.updateProfile(routingID: senderAccountRoutingID, alias: profile.alias, bio: profile.bio)
            }
        default:
            break
        }
        return true
    }

    /// Persist a ratchet-only advance (control payloads with no message row).
    private func persistRatchetAdvance(conv: Conversation, newWatermark: Int, newChain: Data?) async {
        guard let newChain else { return }
        _ = try? await store.database.dbWriter.write { db in
            guard var updated = try Conversation.fetchOne(db, key: conv.id) else { return }
            if updated.recvSeqWatermark == conv.recvSeqWatermark, newWatermark > updated.recvSeqWatermark {
                updated.recvSeqWatermark = newWatermark
                updated.recvChain = newChain.base64EncodedString()
                try updated.save(db)
            }
        }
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
              let session = try? identity.session(with: peerBundle, context: "receipts/\(myDeviceRoutingID)") else { return }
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
    /// second (older peers). Receipts addressed to a specific device (linked
    /// device fan-out) carry that device's routing id as `senderRoutingID`.
    private func handleReceiptEnvelope(
        _ envelope: Envelope, senderBundle: IdentityPublicBundle,
        senderRoutingID: String, isOwnDevice: Bool = false
    ) async {
        var applied: [String] = []
        var state: MessageDeliveryState?
        if let body = envelope.body,
           let session = try? identity.session(with: senderBundle, context: "receipts/\(senderRoutingID)"),
           let payload = try? session.openPayload(body, chainKey: session.initialChainKey),
           let receipt = payload.receipt {
            let s: MessageDeliveryState = receipt.state == .read ? .read : .delivered
            store.markMessageStates(messageIDs: receipt.allMessageIDs, state: s)
            // Fan-out copies are named by their per-recipient envelope id: map
            // each back to the canonical message and advance it too.
            store.applyGroupReceipts(envelopeIDs: receipt.allMessageIDs, state: s)
            applied = receipt.allMessageIDs
            state = s
        } else if let body = envelope.body,
                  let payload = try? JSONDecoder().decode(ReceiptPayload.self, from: body) {
            let s: MessageDeliveryState = payload.state == .read ? .read : .delivered
            store.markMessageStates(messageIDs: payload.allMessageIDs, state: s)
            store.applyGroupReceipts(envelopeIDs: payload.allMessageIDs, state: s)
            applied = payload.allMessageIDs
            state = s
        }
        guard let state, !isOwnDevice, !applied.isEmpty else { return }
        // Receipts forwarded from our own other devices already name canonical
        // ids and must not bounce again; a receipt from a contact is forwarded
        // as canonical message ids so every linked device updates its copy.
        let canonical = canonicalMessageIDs(for: applied)
        guard !canonical.isEmpty else { return }
        await forwardReceiptToOwnDevices(canonicalIDs: canonical, state: state)
    }

    /// Map per-recipient envelope ids to the canonical message ids stored on
    /// every linked device (fan-out copies → parent message; legacy → itself).
    private func canonicalMessageIDs(for ids: [String]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for id in ids {
            if let fanout = store.groupFanout(envelopeID: id) {
                if !fanout.messageID.isEmpty, seen.insert(fanout.messageID).inserted {
                    out.append(fanout.messageID)
                }
            } else if store.message(id: id) != nil, seen.insert(id).inserted {
                out.append(id)
            }
        }
        return out
    }

    /// Forward a receipt (canonical message ids) to our other linked devices,
    /// so a receipt that reached one device updates the copy on all of them.
    private func forwardReceiptToOwnDevices(canonicalIDs: [String], state: MessageDeliveryState) async {
        let devices = ownOtherDevices()
        guard !devices.isEmpty else { return }
        let receiptState: ReceiptPayload.State = state == .read ? .read : .delivered
        for device in devices {
            guard let bundle = device.identity,
                  let session = try? identity.session(with: bundle, context: "receipts/\(myDeviceRoutingID)") else { continue }
            let payload = InnerPayload(receipt: .covering(canonicalIDs, state: receiptState))
            guard let body = try? session.seal(payload: payload, chainKey: session.initialChainKey) else { continue }
            var env = Envelope(type: .receipt, to: bundle.base64, conv: nil, sender: identity.bundle.base64, body: body)
            try? env.sign(with: identity.keystore)
            let contact = ownDeviceContact(device)
            if await sendDirect(env, contact: contact, waitAck: false).connected { continue }
            let relays = relayClients(for: contact)
            guard !relays.isEmpty else { continue }
            await routeViaRelay(env, relays: relays)
        }
    }

    /// Legacy direct-transport receipt (unsealed JSON body).
    private func handleReceipt(_ envelope: Envelope) {
        guard let body = envelope.body,
              let payload = try? JSONDecoder().decode(ReceiptPayload.self, from: body) else { return }
        let state: MessageDeliveryState = payload.state == .read ? .read : .delivered
        store.markMessageStates(messageIDs: payload.allMessageIDs, state: state)
        store.applyGroupReceipts(envelopeIDs: payload.allMessageIDs, state: state)
    }

    /// Mark a conversation read and send ONE read receipt per sending device
    /// covering every message that was still unread — over an open direct
    /// link, otherwise sealed via the relay (relays see only opaque receipts,
    /// PLAN-v5 §6.3). Linked devices each sent their own copy, so each gets
    /// its own receipt naming its envelope ids.
    func markConversationRead(convID: String) {
        store.markRead(convID: convID)
        guard let conv = store.conversation(id: convID) else { return }
        let receiptsEnabled = store.setting(SettingKey.readReceipts) != "0"
        let pairs: [(deviceRoutingID: String, wireID: String)]
        if conv.isGroup {
            // Group threads: mark every unread incoming row read, then send one
            // receipt per sending device naming the envelope ids it sent.
            pairs = store.groupIncomingWireIDs(convID: convID)
        } else {
            pairs = store.markIncomingReadByDevice(convID: convID)
        }
        guard receiptsEnabled, !pairs.isEmpty else { return }
        var byDevice: [String: [String]] = [:]
        for entry in pairs { byDevice[entry.deviceRoutingID, default: []].append(entry.wireID) }
        for (deviceID, ids) in byDevice {
            guard let contact = receiptContact(deviceRoutingID: deviceID) else { continue }
            Task { await sendReceipt(to: contact, ids: ids, state: .read) }
        }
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
            guard id != myAccountRoutingID, seen.insert(id).inserted,
                  let contact = store.contact(routingID: id), !contact.isBlocked else { return nil }
            return contact
        }
        let capped = Array(contacts.prefix(GroupLimits.maxMembers - 1))
        guard !capped.isEmpty else { return nil }

        let myAlias = identity.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let myDelegations = ownDevices().compactMap(\.delegation)
        let me = GroupMember(
            routingID: myAccountRoutingID,
            alias: myAlias.isEmpty ? "Me" : myAlias,
            bundle: identity.accountBundle.base64,
            relay: homeRelayURL,
            devices: myDelegations.isEmpty ? nil : myDelegations
        )
        let members: [GroupMember] = [me] + capped.map { contact in
            let devices = contact.linkedDevices.compactMap(\.delegation)
            return GroupMember(
                routingID: contact.routingID,
                alias: contact.displayName,
                bundle: contact.bundle,
                relay: contact.relayURL,
                devices: devices.isEmpty ? nil : devices
            )
        }
        guard let conv = store.createGroup(name: trimmed, members: members), let groupID = conv.groupID else { return nil }
        let info = GroupInfoPayload(
            id: groupID,
            revision: conv.groupRevision,
            name: conv.title,
            members: members.map {
                .init(
                    alias: $0.alias, pub: $0.bundle, relay: $0.relay,
                    devices: ($0.devices?.isEmpty ?? true) ? nil : $0.devices
                )
            }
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
            members: conv.groupMembers.map {
                .init(
                    alias: $0.alias, pub: $0.bundle, relay: $0.relay,
                    devices: ($0.devices?.isEmpty ?? true) ? nil : $0.devices
                )
            }
        )
        guard let applied = store.applyGroupInfo(
            info, senderRoutingID: myAccountRoutingID, ts: Date().timeIntervalSince1970 * 1000
        ), applied.changed else { return }
        store.appendSystem(
            convID: convID, id: "group-rename-\(UUID().uuidString)",
            text: "You renamed the group to “\(applied.conversation.title)”", incoming: false,
            ts: Date().timeIntervalSince1970 * 1000
        )
        let others = applied.conversation.groupMembers
            .filter { $0.routingID != myAccountRoutingID }
            .compactMap { store.memberContact(routingID: $0.routingID, in: applied.conversation) }
        await sendGroupInfo(info, to: others)
    }

    /// Leave a group on this device (history and thread are removed locally).
    func leaveGroup(convID: String) {
        store.leaveGroup(convID: convID)
    }

    /// Fan `group-info` out pairwise: each recipient gets it as a control
    /// payload on their existing 1:1 ratchet (or hidden ratchet row); with
    /// linked devices this fans out to every device of each recipient plus our
    /// own other devices (so groups appear there too).
    private func sendGroupInfo(_ info: GroupInfoPayload, to contacts: [Contact]) async {
        let payload = InnerPayload(group: info)
        for contact in contacts {
            let memberConv = store.conversation(peerRoutingID: contact.routingID)
                ?? store.ensureRatchetConversation(peerRoutingID: contact.routingID)
            guard let memberConv else { continue }
            await sendControl(payload, convID: memberConv.id, contactOverride: contact)
        }
        // With no fan-out targets on any contact (legacy single-device path),
        // our own linked devices would otherwise never learn about the group.
        if ownOtherDevices().isEmpty == false {
            // sendControl above already included own-device sync copies whenever
            // any contact needed device fan-out; legacy contacts (no linked
            // devices, no own devices?) cannot happen here because having own
            // devices makes needsDeviceFanout true for every contact.
        }
    }

    /// Seal one group payload for every member (except self) over each
    /// member's own pairwise ratchet. Advances nothing in the DB — the caller
    /// commits the returned drafts with the message in one transaction.
    private func sealGroupEnvelopes(
        _ payload: InnerPayload, conv: Conversation, ts: Int
    ) -> [(envelope: Envelope, contact: Contact, draft: GroupFanoutDraft)] {
        guard let groupID = conv.groupID, !groupID.isEmpty else { return [] }
        struct Target {
            let routingID: String
            let bundle: IdentityPublicBundle
            let contact: Contact
            let isOwnDevice: Bool
        }
        var targets: [Target] = []
        for member in conv.groupMembers where member.routingID != myAccountRoutingID {
            if let bundle = member.identity, let contact = store.memberContact(routingID: member.routingID, in: conv) {
                targets.append(Target(routingID: member.routingID, bundle: bundle, contact: contact, isOwnDevice: false))
            }
            // The member's linked devices (delegated bundles from group-info).
            for delegation in member.deviceDelegations where delegation.verify()
                && delegation.primaryRoutingID == member.routingID {
                guard let bundle = delegation.deviceBundle else { continue }
                let contact = store.deviceContact(deviceRoutingID: delegation.deviceRoutingID) ?? Contact(
                    routingID: delegation.deviceRoutingID,
                    bundle: delegation.device,
                    alias: member.alias,
                    relayURL: member.relay,
                    endpointsJSON: "[]",
                    tailscaleInvite: nil,
                    isBlocked: false,
                    addedAt: 0
                )
                targets.append(Target(routingID: delegation.deviceRoutingID, bundle: bundle, contact: contact, isOwnDevice: false))
            }
        }
        // Self-sync copies to our own other linked devices, so every device of
        // ours sees the same group thread.
        for device in ownOtherDevices() {
            guard let bundle = device.identity else { continue }
            targets.append(Target(routingID: device.routingID, bundle: bundle, contact: ownDeviceContact(device), isOwnDevice: true))
        }
        var out: [(envelope: Envelope, contact: Contact, draft: GroupFanoutDraft)] = []
        for target in targets {
            guard let memberConv = store.ensureRatchetConversation(peerRoutingID: target.routingID),
                  let (seq, previousChain) = store.reserveOutgoing(convID: memberConv.id) else { continue }
            guard let session = try? identity.session(with: target.bundle, context: myDeviceRoutingID) else {
                store.releaseOutgoing(convID: memberConv.id, previousChain: previousChain)
                continue
            }
            let chainKey = previousChain.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
            var envelope = Envelope(
                type: .msg,
                to: target.bundle.base64,
                conv: groupID,
                seq: seq,
                ts: ts,
                sender: identity.bundle.base64
            )
            let bindsHeader = target.contact.capabilities.supports(Capability.aadBody)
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
            if !target.isOwnDevice {
                envelope.push = pushPreview(
                    for: payload, envelopeID: envelope.id, convID: conv.id,
                    peer: target.bundle, previewConv: groupID
                )
            }
            guard let data = try? envelope.encoded() else {
                store.releaseOutgoing(convID: memberConv.id, previousChain: previousChain)
                continue
            }
            let draft = GroupFanoutDraft(
                envelopeID: envelope.id,
                memberRoutingID: target.routingID,
                memberConvID: memberConv.id,
                seq: seq,
                nextChain: chainKey.base64EncodedString(),
                envelopeData: data
            )
            out.append((envelope, target.contact, draft))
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
        stamped.deviceDelegation = identity.ownDelegation
        let ts = nowMs
        let sealed = sealGroupEnvelopes(stamped, conv: conv, ts: ts)
        guard !sealed.isEmpty else {
            if let placeholderID { store.markMessageState(messageID: placeholderID, state: .failed) }
            return .queued
        }
        let message = Message(
            id: canonicalID,
            conv: convID,
            senderRoutingID: myAccountRoutingID,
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
        stamped.deviceDelegation = identity.ownDelegation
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
                senderRoutingID: myAccountRoutingID,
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
        for member in conv.groupMembers where member.routingID != myAccountRoutingID {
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
        // Our own linked devices fetch from our account relay(s): make sure the
        // blob is there too when every member lives elsewhere.
        for device in ownOtherDevices() {
            guard let bundle = device.identity,
                  let relay = relayClient(for: ownDeviceContact(device)) else { continue }
            let key = relay.baseURL.absoluteString
            guard uploadedRelays.insert(key).inserted else { continue }
            do {
                try await blob.upload(ciphertext, blobID: blobID, relay: relay, recipient: bundle, progressKey: placeholderID)
                anyUpload = true
            } catch {
                Logger(subsystem: "app.meshage", category: "send")
                    .error("group self-sync blob upload failed on \(key, privacy: .public): \(String(describing: error), privacy: .public)")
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

    // MARK: Linked devices (multi-device — delegated devices + fan-out)

    /// A new device's pending link request shown on the primary for approval.
    struct PendingDeviceLinkRequest: Identifiable, Equatable {
        var id: String { nonce }
        let nonce: String
        let deviceRoutingID: String
        let deviceBundle: String
        let label: String
        let relay: String?
    }

    private struct PendingLinkInvite: Codable {
        var nonce: String
        var label: String
        var createdAt: Double
    }

    private struct OutgoingLinkRequest: Codable {
        var invite: DeviceLinkInvite
        var label: String
        var startedAt: Double
    }

    private static let pendingInviteKey = "device.link.pending"
    private static let outgoingLinkKey = "device.link.outgoing"
    private static let deviceLinkInviteLifetime: TimeInterval = 600

    /// A Contact-shaped record for one of our own linked devices, used to
    /// route self-sync copies and receipts to it (via our account relays).
    private func ownDeviceContact(_ device: AccountDevice) -> Contact {
        let relays = accountRelayURLs()
        let relaysData = (try? JSONEncoder().encode(relays)) ?? Data()
        return Contact(
            routingID: device.routingID,
            bundle: device.bundle,
            alias: identity.alias.isEmpty ? "Me" : identity.alias,
            relayURL: relays.first,
            endpointsJSON: "[]",
            tailscaleInvite: nil,
            isBlocked: false,
            addedAt: 0,
            relayURLsJSON: String(data: relaysData, encoding: .utf8) ?? "[]"
        )
    }

    /// Every device a 1:1 payload for `contact` must reach: the contact's
    /// primary + linked devices, plus our own other linked devices (self-sync).
    private struct DeviceFanoutTarget {
        let routingID: String
        let bundle: IdentityPublicBundle
        let contact: Contact
        let isOwnDevice: Bool
    }

    private func oneToOneTargets(contact: Contact) -> [DeviceFanoutTarget] {
        var targets: [DeviceFanoutTarget] = []
        if let primary = contact.identity {
            targets.append(DeviceFanoutTarget(routingID: contact.routingID, bundle: primary, contact: contact, isOwnDevice: false))
        }
        for device in contact.linkedDevices {
            guard let delegation = device.delegation, delegation.verify(),
                  delegation.primaryRoutingID == contact.routingID,
                  let bundle = device.identity else { continue }
            let dc = store.deviceContact(deviceRoutingID: device.routingID) ?? Contact(
                routingID: device.routingID,
                bundle: device.bundle,
                alias: contact.displayName,
                relayURL: contact.relayURL,
                endpointsJSON: "[]",
                tailscaleInvite: nil,
                isBlocked: contact.isBlocked,
                addedAt: contact.addedAt,
                capsJSON: contact.capsJSON,
                relayURLsJSON: contact.relayURLsJSON
            )
            targets.append(DeviceFanoutTarget(routingID: device.routingID, bundle: bundle, contact: dc, isOwnDevice: false))
        }
        for device in ownOtherDevices() {
            guard let bundle = device.identity else { continue }
            targets.append(DeviceFanoutTarget(routingID: device.routingID, bundle: bundle, contact: ownDeviceContact(device), isOwnDevice: true))
        }
        return targets
    }

    /// Seal a 1:1 payload once per target device over each device's own
    /// pairwise ratchet. Self-sync copies carry `syncPeer` (the conversation
    /// peer's account routing id) so our other devices file them as outgoing.
    private func sealDeviceEnvelopes(
        _ payload: InnerPayload, conv: Conversation, contact: Contact, ts: Int
    ) -> [(envelope: Envelope, contact: Contact, draft: GroupFanoutDraft)] {
        var out: [(envelope: Envelope, contact: Contact, draft: GroupFanoutDraft)] = []
        for target in oneToOneTargets(contact: contact) {
            guard let ratchetRow = store.ensureRatchetConversation(peerRoutingID: target.routingID),
                  let (seq, previousChain) = store.reserveOutgoing(convID: ratchetRow.id) else { continue }
            guard let session = try? identity.session(with: target.bundle, context: myDeviceRoutingID) else {
                store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
                continue
            }
            let chainKey = previousChain.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
            var variant = payload
            variant.syncPeer = target.isOwnDevice ? contact.routingID : nil
            var envelope = Envelope(
                type: .msg,
                to: target.bundle.base64,
                conv: conv.id,
                seq: seq,
                ts: ts,
                sender: identity.bundle.base64
            )
            let bindsHeader = target.contact.capabilities.supports(Capability.aadBody)
            let aad = bindsHeader ? (try? envelope.headerBytes()) : nil
            guard let body = try? session.seal(payload: variant, chainKey: chainKey, aad: aad) else {
                store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
                continue
            }
            envelope.body = body
            do {
                try envelope.sign(with: identity.keystore)
            } catch {
                store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
                continue
            }
            if !target.isOwnDevice {
                envelope.push = pushPreview(for: variant, envelopeID: envelope.id, convID: conv.id, peer: target.bundle)
            }
            guard let data = try? envelope.encoded() else {
                store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
                continue
            }
            let draft = GroupFanoutDraft(
                envelopeID: envelope.id,
                memberRoutingID: target.routingID,
                memberConvID: ratchetRow.id,
                seq: seq,
                nextChain: chainKey.base64EncodedString(),
                envelopeData: data
            )
            out.append((envelope, target.contact, draft))
        }
        return out
    }

    /// Send a 1:1 message/attachment to every device of `contact` plus our own
    /// other devices. One local row (canonical id shared by all copies), one
    /// fan-out row + outbox row per device copy.
    @discardableResult
    private func sendPayloadFanout(
        _ payload: InnerPayload, kind: Message.Kind, convID: String,
        text: String?, attachmentJSON: String?,
        replacingPlaceholder placeholderID: String? = nil
    ) async -> SentVia {
        guard let conv = store.conversation(id: convID),
              let contact = store.contact(routingID: conv.peerRoutingID),
              !contact.isBlocked else { return .queued }
        let canonicalID = payload.groupMessageID ?? UUID().uuidString.lowercased()
        var stamped = payload
        stamped.groupMessageID = canonicalID
        stamped.deviceDelegation = identity.ownDelegation
        stamped.syncPeer = nil
        let ts = nowMs
        let sealed = sealDeviceEnvelopes(stamped, conv: conv, contact: contact, ts: ts)
        guard !sealed.isEmpty else {
            if let placeholderID { store.markMessageState(messageID: placeholderID, state: .failed) }
            return .queued
        }
        let message = Message(
            id: canonicalID,
            conv: convID,
            senderRoutingID: myAccountRoutingID,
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

    /// Fan a 1:1 control payload (reaction, edit, delete, timer, profile,
    /// group-info) out to every device of `contact` + our own other devices.
    @discardableResult
    private func sendControlFanout(_ payload: InnerPayload, convID: String, contact: Contact) async -> Bool {
        guard let conv = store.conversation(id: convID) else { return false }
        var stamped = payload
        stamped.deviceDelegation = identity.ownDelegation
        stamped.syncPeer = nil
        let sealed = sealDeviceEnvelopes(stamped, conv: conv, contact: contact, ts: nowMs)
        guard !sealed.isEmpty else { return false }
        store.commitGroupControlFanout(convID: convID, drafts: sealed.map(\.draft))
        for item in sealed {
            _ = await dispatch(item.envelope, contact: item.contact)
        }
        return true
    }

    /// 1:1 attachment for multi-device contacts: encrypt once under a random
    /// content key, upload the ciphertext to every distinct relay among the
    /// target devices (contact devices + our own devices), then announce via
    /// the device fan-out path.
    private func sendAttachmentFanout(
        convID: String, contact: Contact, data: Data, name: String, mimeType: String,
        caption: String?, durationMs: Int?, replyTo: String?
    ) async {
        guard let conv = store.conversation(id: convID) else { return }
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
                blobID: blobID, name: name, mimeType: mimeType, size: data.count,
                sha256: Data(SHA256.hash(data: ciphertext)).hexString,
                key: BlobCrypto.base64(contentKey), durationMs: durationMs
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
                id: placeholderID, conv: convID, senderRoutingID: myAccountRoutingID,
                seq: 0, ts: now * 1000, kind: .attachment, text: captionText,
                attachmentJSON: attachmentJSON, callJSON: nil, direction: "out",
                state: MessageDeliveryState.sending.rawValue, receivedAt: now, replyTo: replyTo
            )
        )
        var uploadedRelays = Set<String>()
        var anyUpload = false
        for target in oneToOneTargets(contact: contact) {
            guard let relay = relayClient(for: target.contact) else { continue }
            let key = relay.baseURL.absoluteString
            guard uploadedRelays.insert(key).inserted else { continue }
            do {
                try await blob.upload(ciphertext, blobID: blobID, relay: relay, recipient: target.bundle, progressKey: placeholderID)
                anyUpload = true
            } catch {
                Logger(subsystem: "app.meshage", category: "send")
                    .error("device fan-out blob upload failed on \(key, privacy: .public): \(String(describing: error), privacy: .public)")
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
        await sendPayloadFanout(
            payload, kind: .attachment, convID: convID,
            text: captionText, attachmentJSON: attachmentJSON,
            replacingPlaceholder: placeholderID
        )
    }

    /// Send a control payload directly to one of our own linked devices over a
    /// hidden pairwise ratchet row (used for welcome, group-info backfill and
    /// contact sync). Persists an outbox row so it retries like any message.
    @discardableResult
    private func sendControlToDevice(_ payload: InnerPayload, device: AccountDevice) async -> Bool {
        guard let bundle = device.identity,
              let ratchetRow = store.ensureRatchetConversation(peerRoutingID: device.routingID),
              let (seq, previousChain) = store.reserveOutgoing(convID: ratchetRow.id) else { return false }
        guard let session = try? identity.session(with: bundle, context: myDeviceRoutingID) else {
            store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
            return false
        }
        let chainKey = previousChain.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
        var envelope = Envelope(
            type: .msg, to: bundle.base64, conv: ratchetRow.id, seq: seq,
            ts: nowMs, sender: identity.bundle.base64
        )
        guard let body = try? session.seal(payload: payload, chainKey: chainKey) else {
            store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
            return false
        }
        envelope.body = body
        do {
            try envelope.sign(with: identity.keystore)
        } catch {
            store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
            return false
        }
        guard let data = try? envelope.encoded() else {
            store.releaseOutgoing(convID: ratchetRow.id, previousChain: previousChain)
            return false
        }
        store.commitOutgoingControl(
            messageID: envelope.id, convID: ratchetRow.id, seq: seq,
            nextChain: chainKey.base64EncodedString(), envelopeData: data
        )
        _ = await dispatch(envelope, contact: ownDeviceContact(device))
        return true
    }

    /// Send a control payload to every other linked device of our account.
    private func sendControlToOwnDevices(_ payload: InnerPayload) async {
        var stamped = payload
        stamped.deviceDelegation = identity.ownDelegation
        for device in ownOtherDevices() {
            _ = await sendControlToDevice(stamped, device: device)
        }
    }

    /// Push the current contact list to our other linked devices (called after
    /// adding/accepting a contact on the primary).
    func syncContactsToOwnDevices() async {
        guard !ownOtherDevices().isEmpty else { return }
        await sendControlToOwnDevices(InnerPayload(contacts: store.syncedContacts()))
    }

    // MARK: Linking flow

    private static func randomNonceHex() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Primary side: start pairing. Returns the invite to show as a QR (and
    /// stores the one-time nonce for the incoming request).
    func createDeviceLinkInvite(label: String) -> DeviceLinkInvite? {
        guard !identity.isLinkedDevice else { return nil }
        let nonce = Self.randomNonceHex()
        let pending = PendingLinkInvite(nonce: nonce, label: label, createdAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(pending) {
            store.setSetting(Self.pendingInviteKey, String(data: data, encoding: .utf8))
        }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return DeviceLinkInvite(
            primary: identity.accountBundle.base64,
            relay: homeRelayURL,
            nonce: nonce,
            label: trimmed.isEmpty ? nil : String(trimmed.prefix(64))
        )
    }

    /// Primary side: stop waiting for a device to scan the invite.
    func cancelDeviceLinkInvite() {
        store.setSetting(Self.pendingInviteKey, nil)
        pendingDeviceLinkRequest = nil
    }

    /// Primary side: a new device scanned our invite and sent its request.
    private func handleDeviceLinkRequest(
        _ request: DeviceLinkRequest, senderBundle: IdentityPublicBundle, senderRoutingID: String
    ) async {
        guard !identity.isLinkedDevice,
              let raw = store.setting(Self.pendingInviteKey),
              let data = raw.data(using: .utf8),
              let pending = try? JSONDecoder().decode(PendingLinkInvite.self, from: data),
              pending.nonce == request.nonce,
              Date().timeIntervalSince1970 - pending.createdAt < Self.deviceLinkInviteLifetime,
              let requestedBundle = request.bundle,
              requestedBundle.base64 == senderBundle.base64,
              Fingerprint.routingID(for: requestedBundle) == senderRoutingID else { return }
        pendingDeviceLinkRequest = PendingDeviceLinkRequest(
            nonce: request.nonce,
            deviceRoutingID: senderRoutingID,
            deviceBundle: senderBundle.base64,
            label: String(request.label.prefix(64)),
            relay: request.relay
        )
    }

    /// Primary side: dismiss a pending request (and invalidate the invite).
    func denyDeviceLinkRequest() {
        pendingDeviceLinkRequest = nil
        store.setSetting(Self.pendingInviteKey, nil)
    }

    /// Primary side: authorize the requesting device, send it a welcome
    /// (account state + contacts + relays), announce it to contacts and bring
    /// it up to date on existing groups.
    @discardableResult
    func approveDeviceLinkRequest(_ request: PendingDeviceLinkRequest) async -> Bool {
        guard !identity.isLinkedDevice,
              let deviceBundle = IdentityPublicBundle(base64: request.deviceBundle),
              let deviceFp = deviceBundle.fingerprint,
              deviceFp.hexString == request.deviceRoutingID,
              let delegation = try? DeviceDelegation.make(
                  primaryKeystore: identity.keystore,
                  device: deviceBundle,
                  label: request.label.isEmpty ? "Linked device" : request.label
              ) else { return false }
        var devices = ownDevices()
        if !devices.contains(where: { $0.isPrimary }) {
            devices.insert(AccountDevice(
                routingID: myAccountRoutingID, bundle: identity.accountBundle.base64,
                label: identity.alias.isEmpty ? "Primary" : identity.alias,
                delegation: nil, isPrimary: true
            ), at: 0)
        }
        let newDevice = AccountDevice(
            routingID: request.deviceRoutingID, bundle: deviceBundle.base64,
            label: delegation.label, delegation: delegation, isPrimary: false
        )
        if let index = devices.firstIndex(where: { $0.routingID == newDevice.routingID }) {
            devices[index] = newDevice
        } else {
            devices.append(newDevice)
        }
        store.setAccountDevices(devices)
        pendingDeviceLinkRequest = nil
        store.setSetting(Self.pendingInviteKey, nil)

        // 1. Welcome the new device FIRST (seq 1 on its ratchet row, before any
        //    other payload touches that row — the unlinked device can only
        //    open the welcome from an unknown sender).
        let welcome = DeviceLinkPayload(
            action: .welcome,
            delegation: delegation,
            accountAlias: identity.alias,
            accountBio: identity.bio,
            devices: devices.compactMap(\.delegation),
            contacts: store.syncedContacts(),
            relays: accountRelayURLs()
        )
        _ = await sendControlToDevice(InnerPayload(deviceLink: welcome), device: newDevice)

        // 2. Update our own member entry in every group (its delegated device
        //    list) and tell the other members — so their group fan-out starts
        //    reaching the new device too.
        await syncOwnDevicesIntoGroups()

        // 3. Bring it up to date on existing groups (membership + name).
        for group in store.conversations where group.isGroup {
            guard let groupID = group.groupID, !groupID.isEmpty else { continue }
            let info = GroupInfoPayload(
                id: groupID, revision: group.groupRevision, name: group.title,
                members: group.groupMembers.map {
                    .init(alias: $0.alias, pub: $0.bundle, relay: $0.relay,
                          devices: ($0.devices?.isEmpty ?? true) ? nil : $0.devices)
                }
            )
            _ = await sendControlToDevice(InnerPayload(group: info), device: newDevice)
        }

        // 4. Backfill recent conversation history (1:1 + groups) so the new
        //    device opens with the timeline instead of an empty screen.
        await sendHistoryToDevice(newDevice)

        // 5. Tell every capable contact (and our other devices) about it.
        await announceDeviceLink(DeviceLinkPayload(action: .link, delegation: delegation), excluding: newDevice.routingID)
        return true
    }

    /// Re-seal recent history of every conversation to a newly linked device,
    /// batched over their pairwise ratchet (after welcome + contacts + groups).
    private func sendHistoryToDevice(_ device: AccountDevice) async {
        let batchSize = 40
        for conv in store.conversations where !conv.isHidden {
            let synced = store.historyForSync(convID: conv.id, limit: 200)
            guard !synced.isEmpty else { continue }
            let isGroup = conv.isGroup
            let groupID = conv.groupID ?? ""
            if isGroup && groupID.isEmpty { continue }
            let peer = conv.peerRoutingID
            var index = 0
            while index < synced.count {
                let end = min(index + batchSize, synced.count)
                let batch = Array(synced[index..<end])
                let payload = InnerPayload(history: HistorySyncPayload(
                    peer: isGroup ? nil : peer,
                    groupID: isGroup ? groupID : nil,
                    messages: batch
                ))
                _ = await sendControlToDevice(payload, device: device)
                index = end
            }
        }
    }

    /// Reflect our own linked-device list into every group's member entry (the
    /// `me` member's `devices`) and re-send `group-info` to the other members
    /// when it changed. Keeps group fan-out reaching newly linked devices.
    private func syncOwnDevicesIntoGroups() async {
        let myDelegations = ownDevices().compactMap(\.delegation)
        let now = Date().timeIntervalSince1970 * 1000
        for group in store.conversations where group.isGroup {
            guard let groupID = group.groupID, !groupID.isEmpty else { continue }
            var members = group.groupMembers
            guard let index = members.firstIndex(where: { $0.routingID == myAccountRoutingID }) else { continue }
            let current = Set((members[index].devices ?? []).map(\.deviceRoutingID))
            let updated = Set(myDelegations.map(\.deviceRoutingID))
            guard current != updated else { continue }
            members[index].devices = myDelegations.isEmpty ? nil : myDelegations
            let info = GroupInfoPayload(
                id: groupID,
                revision: group.groupRevision + 1,
                name: group.title,
                members: members.map {
                    .init(alias: $0.alias, pub: $0.bundle, relay: $0.relay,
                          devices: ($0.devices?.isEmpty ?? true) ? nil : $0.devices)
                }
            )
            guard let applied = store.applyGroupInfo(info, senderRoutingID: myAccountRoutingID, ts: now) else { continue }
            let others = applied.conversation.groupMembers
                .filter { $0.routingID != myAccountRoutingID }
                .compactMap { store.memberContact(routingID: $0.routingID, in: applied.conversation) }
            await sendGroupInfo(info, to: others)
        }
    }

    /// Primary side: revoke a linked device (contacts stop fanning out to it;
    /// the device itself is told and wipes its local account).
    func revokeDevice(_ device: AccountDevice) async {
        guard !identity.isLinkedDevice, !device.isPrimary,
              let delegation = device.delegation else { return }
        store.removeAccountDevice(routingID: device.routingID)
        // Update group member entries (drop the revoked device) and notify
        // group members, then tell the revoked device (it wipes its local
        // account) and every capable contact + our remaining devices.
        await syncOwnDevicesIntoGroups()
        _ = await sendControlToDevice(
            InnerPayload(deviceLink: DeviceLinkPayload(action: .revoke, delegation: delegation)),
            device: device
        )
        await announceDeviceLink(DeviceLinkPayload(action: .revoke, delegation: delegation))
    }

    /// Fan a `device-link` link/revoke announcement out to every capable
    /// contact (all their devices) and to our own other devices.
    private func announceDeviceLink(_ link: DeviceLinkPayload, excluding deviceID: String? = nil) async {
        let inner = InnerPayload(deviceLink: link)
        for contact in store.contacts where !contact.isBlocked && contact.capabilities.supports(Capability.deviceLink) {
            guard let conv = store.conversation(peerRoutingID: contact.routingID) else { continue }
            _ = await sendControl(inner, convID: conv.id)
        }
        for device in ownOtherDevices() where device.routingID != deviceID {
            _ = await sendControlToDevice(inner, device: device)
        }
    }

    /// Apply a `device-link` link/revoke payload received from a contact
    /// (primary device) or from one of our own devices.
    private func handleDeviceLinkPayload(_ link: DeviceLinkPayload, sender: ResolvedSender) async {
        guard link.delegation.verify() else { return }
        let delegation = link.delegation
        switch link.action {
        case .link:
            if sender.isOwnDevice {
                store.addAccountDevice(AccountDevice(
                    routingID: delegation.deviceRoutingID, bundle: delegation.device,
                    label: delegation.label, delegation: delegation, isPrimary: false
                ))
            } else if sender.accountRoutingID == delegation.primaryRoutingID,
                      sender.deviceRoutingID == sender.accountRoutingID,
                      store.contact(routingID: sender.accountRoutingID) != nil {
                store.upsertLinkedDevice(
                    LinkedDevice(routingID: delegation.deviceRoutingID, bundle: delegation.device, label: delegation.label, delegation: delegation),
                    forContact: sender.accountRoutingID
                )
            }
        case .revoke:
            if sender.isOwnDevice {
                if delegation.deviceRoutingID == myDeviceRoutingID {
                    await performLocalUnlink()
                } else {
                    store.removeAccountDevice(routingID: delegation.deviceRoutingID)
                    // A secondary device asked the primary to revoke it: tell
                    // contacts (and the revoked device) so nobody keeps sending
                    // copies to it.
                    await announceDeviceLink(DeviceLinkPayload(action: .revoke, delegation: delegation))
                }
            } else if sender.accountRoutingID == delegation.primaryRoutingID,
                      sender.deviceRoutingID == sender.accountRoutingID {
                store.removeLinkedDevice(routingID: delegation.deviceRoutingID, fromContact: sender.accountRoutingID)
            }
        case .welcome:
            break // handled from unknown senders before a contact exists
        }
    }

    /// New device side: send a link request to the primary from a scanned
    /// invite. Waits for the relay socket, stores the pending request so the
    /// welcome can be validated, and returns whether the request was routed.
    func submitDeviceLinkRequest(invite: DeviceLinkInvite, label: String) async -> Bool {
        guard !identity.isLinkedDevice,
              let primaryBundle = invite.primaryBundle,
              primaryBundle.base64 != identity.bundle.base64 else { return false }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceLabel = trimmed.isEmpty ? "Linked device" : String(trimmed.prefix(64))
        if let relayString = invite.relay, let normalized = RelayURL.normalize(relayString) {
            store.setSetting(SettingKey.relayURL, normalized.baseURL)
            store.setSetting(SettingKey.relayURLImplicit, normalized.schemeExplicit ? nil : "1")
        }
        restartRelay()
        if let relay = relayClient {
            if relay.state != .connected { relay.connect() }
            for _ in 0..<40 {
                if relay.state == .connected { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        let outgoing = OutgoingLinkRequest(invite: invite, label: deviceLabel, startedAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(outgoing) {
            store.setSetting(Self.outgoingLinkKey, String(data: data, encoding: .utf8))
        }
        let request = DeviceLinkRequest(
            device: identity.bundle.base64, label: deviceLabel,
            nonce: invite.nonce, relay: homeRelayURL
        )
        guard let session = try? identity.session(with: primaryBundle, context: myDeviceRoutingID),
              let body = try? session.seal(payload: InnerPayload(deviceLinkRequest: request), chainKey: session.initialChainKey) else {
            return false
        }
        var envelope = Envelope(
            type: .msg, to: primaryBundle.base64, conv: nil, seq: 1,
            ts: nowMs, sender: identity.bundle.base64, body: body
        )
        try? envelope.sign(with: identity.keystore)
        guard let relay = relayClient, relay.state == .connected else { return false }
        do {
            try await relay.route(envelope)
            return true
        } catch {
            return false
        }
    }

    /// New device side: cancel a pending link request (before welcome).
    func cancelOutgoingDeviceLink() {
        store.setSetting(Self.outgoingLinkKey, nil)
    }

    /// New device side: the primary's `welcome` arrived. Validate it against
    /// the pending invite, install the account binding, account devices,
    /// relays and contacts, then reconnect as the linked device.
    private func handleDeviceLinkWelcome(
        _ link: DeviceLinkPayload, senderBundle: IdentityPublicBundle, senderRoutingID: String, envelope: Envelope
    ) async {
        guard link.action == .welcome,
              link.delegation.verify(),
              link.delegation.device == identity.bundle.base64,
              let raw = store.setting(Self.outgoingLinkKey),
              let data = raw.data(using: .utf8),
              let pending = try? JSONDecoder().decode(OutgoingLinkRequest.self, from: data),
              pending.invite.primary == link.delegation.primary,
              senderRoutingID == link.delegation.primaryRoutingID,
              let primaryBundle = link.delegation.primaryBundle else { return }
        let alias = (link.accountAlias?.isEmpty == false)
            ? link.accountAlias!
            : (pending.label.isEmpty ? "Me" : pending.label)
        let bio = link.accountBio ?? ""
        identity.installLinkedAccount(primaryBundle: primaryBundle, delegation: link.delegation, alias: alias, bio: bio)
        guard identity.isLinkedDevice else { return }

        var devices: [AccountDevice] = [AccountDevice(
            routingID: link.delegation.primaryRoutingID,
            bundle: link.delegation.primary,
            label: "Primary device",
            delegation: nil,
            isPrimary: true
        )]
        for d in (link.devices ?? []) + [link.delegation] where d.verify()
            && d.primaryRoutingID == link.delegation.primaryRoutingID {
            guard !devices.contains(where: { $0.routingID == d.deviceRoutingID }) else { continue }
            devices.append(AccountDevice(
                routingID: d.deviceRoutingID, bundle: d.device,
                label: d.label, delegation: d, isPrimary: false
            ))
        }
        store.setAccountDevices(devices)

        if let relays = link.relays, let first = relays.first, let normalized = RelayURL.normalize(first) {
            store.setSetting(SettingKey.relayURL, normalized.baseURL)
            store.setSetting(SettingKey.relayURLImplicit, normalized.schemeExplicit ? nil : "1")
            let backups = relays.dropFirst().compactMap { RelayURL.normalize($0)?.baseURL }
            if !backups.isEmpty, let bd = try? JSONEncoder().encode(Array(backups)) {
                store.setSetting(SettingKey.relayBackups, String(data: bd, encoding: .utf8))
            }
        }
        store.applySyncedContacts(link.contacts ?? [])
        store.setSetting(Self.outgoingLinkKey, nil)
        restartRelay()
        // Settle the welcome's ratchet position on the hidden row so the
        // payloads that follow (group info, history batches) chain cleanly.
        if let session = try? identity.session(with: senderBundle, context: senderRoutingID),
           let ratchet = store.ensureRatchetConversation(peerRoutingID: senderRoutingID) {
            let seq = envelope.seq ?? 1
            let advanced = advanceWatermark(conv: ratchet, upto: seq, session: session)
            await persistRatchetAdvance(conv: ratchet, newWatermark: advanced.watermark, newChain: advanced.chain)
        }
    }

    /// Secondary device side: ask the primary to revoke this device, then wipe
    /// local account state and return to onboarding.
    func unlinkThisDevice() async {
        guard identity.isLinkedDevice, let delegation = identity.ownDelegation else { return }
        if let primary = ownDevices().first(where: { $0.isPrimary }) {
            let payload = InnerPayload(deviceLink: DeviceLinkPayload(action: .revoke, delegation: delegation))
            _ = await sendControlToDevice(payload, device: primary)
            try? await Task.sleep(for: .milliseconds(400))
        }
        await performLocalUnlink()
    }

    /// Wipe account state on this device (revoked / unlinked) and reset to a
    /// fresh identity so onboarding shows again.
    private func performLocalUnlink() async {
        stopRelay()
        for session in directSessions.values {
            session.receiveLoop.cancel()
            await session.transport.close()
        }
        directSessions.removeAll()
        reachability.removeAll()
        pendingDeviceLinkRequest = nil
        store.wipeForUnlink()
        await identity.resetLinkedAccount()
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
