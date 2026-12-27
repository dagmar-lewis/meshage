import Foundation
import GRDB
import Logging
import MeshCore
import RelayCore
import XCTest
@testable import Meshage

// MARK: - Relay-side test doubles

/// Records what the relay would have asked the push gateway to send.
final class RecordingPush: PushNotifying, @unchecked Sendable {
    struct Delivery: Equatable {
        let routingID: String
        let kind: PushNotifyKind
        let context: PushContext
    }

    private let lock = NSLock()
    private var items: [Delivery] = []

    func notifyOffline(routingID: String, kind: PushNotifyKind, context: PushContext) async {
        lock.withLock { items.append(Delivery(routingID: routingID, kind: kind, context: context)) }
    }

    func registerToken(routingID: String, token: RelayPushToken) async {}

    var deliveries: [Delivery] { lock.withLock { items } }
}

/// Minimal glass-box `ClientSocket`: the hub writes into it, the test wire
/// reads from it. One waiter at a time (the client pumps sequentially).
final class HubSocket: ClientSocket, @unchecked Sendable {
    let connectionID = UUID().uuidString
    let peer = "in-process"

    private let lock = NSLock()
    private var inbound: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false

    var isClosed: Bool { lock.withLock { closed } }

    /// Hub → client.
    func send(_ data: Data) async throws {
        let pending: CheckedContinuation<Data, Error>? = try lock.withLock {
            guard !closed else { throw RelaySocket.SocketError.closed }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            inbound.append(data)
            return nil
        }
        pending?.resume(returning: data)
    }

    /// Client → test: the next frame the hub wrote.
    func next() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            lock.lock()
            if closed {
                lock.unlock()
                cont.resume(throwing: RelaySocket.SocketError.closed)
                return
            }
            if !inbound.isEmpty {
                let data = inbound.removeFirst()
                lock.unlock()
                cont.resume(returning: data)
                return
            }
            waiter = cont
            lock.unlock()
        }
    }

    func close() async {
        let pending: CheckedContinuation<Data, Error>? = lock.withLock {
            closed = true
            let w = waiter
            waiter = nil
            inbound.removeAll()
            return w
        }
        pending?.resume(throwing: RelaySocket.SocketError.closed)
    }
}

/// `RelayWire` that talks to a real `RelayCore.WebSocketHub` in-process — no
/// sockets, no ports, the same handshake, routing, limits and store code the
/// deployed relay runs.
actor HubWire: RelayWire {
    private let hub: WebSocketHub
    private var socket: HubSocket?

    init(hub: WebSocketHub) {
        self.hub = hub
    }

    var isOpen: Bool {
        guard let socket else { return false }
        return !socket.isClosed
    }

    func open(_ url: URL) async {
        // Every open is a fresh connection: the hub hands out a new challenge.
        let fresh = HubSocket()
        socket = fresh
        await hub.accept(socket: fresh)
    }

    func close() async {
        guard let socket else { return }
        self.socket = nil
        await hub.disconnect(socket: socket)
        await socket.close()
    }

    func send(_ data: Data) async throws {
        guard let socket, !socket.isClosed else { throw RelaySocket.SocketError.closed }
        await hub.handleFrame(data, from: socket)
    }

    func receiveOnce() async throws -> Data {
        guard let socket else { throw RelaySocket.SocketError.closed }
        return try await socket.next()
    }

    func ping(timeout: Duration) async throws {
        guard let socket, !socket.isClosed else { throw RelaySocket.SocketError.closed }
    }
}

/// `RelayWire` for a relay URL no test relay stands behind: every operation
/// fails the way a dead server would.
actor OfflineWire: RelayWire {
    var isOpen: Bool { false }
    func open(_ url: URL) async {}
    func close() async {}
    func send(_ data: Data) async throws { throw RelaySocket.SocketError.closed }
    func receiveOnce() async throws -> Data { throw RelaySocket.SocketError.closed }
    func ping(timeout: Duration) async throws { throw RelaySocket.SocketError.closed }
}

/// HTTP side of a relay, answered from the in-process relay's stores.
struct HubHTTP: RelayHTTP {
    let services: RelayCoreServices

    func register(baseURL: URL, keystore: any IdentityKeystore) async throws {
        // The hub registers identities on the signed hello; nothing to do.
    }

    func putBlob(
        baseURL: URL, id: String, data: Data, recipient: IdentityPublicBundle,
        ttlSeconds: Int?, oneShot: Bool, keystore: any IdentityKeystore,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        let sha = Hashing.sha256Hex(data)
        let recipientID = Fingerprint.routingID(for: recipient)
        let message = "PUT:\(id):\(sha):\(recipientID):\(ttlSeconds ?? 0):\(oneShot ? 1 : 0)"
        let sig = try keystore.sign(Data(message.utf8))
        guard keystore.publicBundle.verify(signature: sig, over: Data(message.utf8)) else {
            throw MeshCoreError.cryptoFailure("blob signature")
        }
        let owner = Fingerprint.routingID(for: keystore.publicBundle)
        let expiry = ttlSeconds.map { Date().addingTimeInterval(Double(min($0, services.config.ttlDays * 86_400))) }
        try await services.blobs.put(
            id: id, data: data, maxBytes: services.config.maxBlobBytes, owner: owner,
            recipient: recipientID, sha256: sha, expiresAt: expiry, oneShot: oneShot
        )
        progress?(Int64(data.count), Int64(data.count))
    }

    func getBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws -> Data {
        try await services.blobs.get(id: id, ttlDays: services.config.ttlDays)
    }

    func ackBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws {
        _ = await services.blobs.delete(id: id)
    }
}

/// Pin storage that lives in memory instead of UserDefaults.
final class MemoryPinStore: RelayPinStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: IdentityPublicBundle] = [:]

    func pinned(host: String) -> IdentityPublicBundle? {
        lock.withLock { store[host.lowercased()] }
    }

    func set(_ bundle: IdentityPublicBundle?, host: String) {
        lock.withLock { store[host.lowercased()] = bundle }
    }
}

/// One real relay, running in-process: `RelayCoreServices` (hub + SQLite
/// stores + limits) in a throwaway directory.
final class InProcessRelay {
    let url: String
    let services: RelayCoreServices
    let push = RecordingPush()
    let pins: MemoryPinStore

    var hub: WebSocketHub { services.hub }
    var inbox: InboxStore { services.inbox }
    var blocklist: BlocklistStore { services.blocklist }
    var blobs: BlobStore { services.blobs }

    init(
        url: String,
        pins: MemoryPinStore = MemoryPinStore(),
        signedChallenge: Bool = true,
        mutate: (inout RelayConfig) -> Void = { _ in }
    ) throws {
        self.url = url
        self.pins = pins
        var config = RelayConfig()
        config.dataDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshage-app-tests-\(UUID().uuidString)", isDirectory: true).path
        // A CI volume can be smaller than the production 1 GiB watermark.
        config.minFreeBytes = 0
        // Tests are not about abuse limits.
        config.identityMessageBurst = 100_000
        config.identityMessageRefillPerSecond = 100_000
        config.identityFetchPerMinute = 100_000
        config.ephemeralPerMinute = 100_000
        config.dailyMessageLimit = 1_000_000
        config.wsMessageBurstPerMinute = 100_000
        config.maxBlockListEntries = 500
        config.maxPerSenderUnacked = 100_000
        config.maxInboxBytes = 1_000_000_000
        mutate(&config)
        services = try RelayCoreServices(
            config: config,
            logger: Logger(label: "app-tests-relay"),
            push: push,
            loadIdentity: signedChallenge
        )
    }

    func inboxCount(_ routingID: String) async -> Int {
        await inbox.count(routingID: routingID)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: services.config.dataDir)
    }
}

// MARK: - Direct-path doubles

/// A pair of in-memory `PeerTransport`s: what one sends, the other receives.
final class PipeTransport: PeerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [Envelope] = []
    private var waiter: CheckedContinuation<Envelope, Error>?
    private var closed = false
    private var _sent: [Envelope] = []
    /// Simulates a peer that receives but never acks over the direct link.
    var dropAcks = false
    private weak var peer: PipeTransport?

    static func pair() -> (PipeTransport, PipeTransport) {
        let a = PipeTransport()
        let b = PipeTransport()
        a.peer = b
        b.peer = a
        return (a, b)
    }

    var sent: [Envelope] { lock.withLock { _sent } }

    func send(_ envelope: Envelope) async throws {
        guard !(dropAcks && envelope.type == .ack) else { return }
        lock.withLock { _sent.append(envelope) }
        peer?.deliver(envelope)
    }

    private func deliver(_ envelope: Envelope) {
        let pending: CheckedContinuation<Envelope, Error>? = lock.withLock {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            inbound.append(envelope)
            return nil
        }
        pending?.resume(returning: envelope)
    }

    func receive() async throws -> Envelope {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Envelope, Error>) in
            lock.lock()
            if closed {
                lock.unlock()
                cont.resume(throwing: MeshCoreError.transportClosed)
                return
            }
            if !inbound.isEmpty {
                let envelope = inbound.removeFirst()
                lock.unlock()
                cont.resume(returning: envelope)
                return
            }
            waiter = cont
            lock.unlock()
        }
    }

    func close() async {
        let pending: CheckedContinuation<Envelope, Error>? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            let w = waiter
            waiter = nil
            return w
        }
        pending?.resume(throwing: MeshCoreError.transportClosed)
        // A real link dies for both ends; closing one side must break the other.
        if let peer, !peer.isClosed { await peer.close() }
    }

    private var isClosed: Bool { lock.withLock { closed } }
}

/// Hands out pre-built transports and counts dials.
final class PipeConnector: EndpointConnector, @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [PipeTransport]
    private var _dialCount = 0

    init(_ transports: [PipeTransport] = []) {
        self.transports = transports
    }

    var dialCount: Int { lock.withLock { _dialCount } }

    func enqueue(_ transport: PipeTransport) {
        lock.withLock { transports.append(transport) }
    }

    func connect(_ endpoint: Endpoint, pinnedFingerprint: Data) async throws -> any PeerTransport {
        try lock.withLock {
            _dialCount += 1
            guard !transports.isEmpty else { throw MeshCoreError.transportClosed }
            return transports.removeFirst()
        }
    }
}

// MARK: - A full app stack on one identity

/// One "phone": a software identity, its own in-memory database, a real
/// `ChatStore` and a real `MessageService` whose relay clients speak to the
/// in-process relays through `HubWire`.
@MainActor
final class TestDevice {
    let identity: SoftwareIdentity
    let store: ChatStore
    let messages: MessageService

    private let relays: [String: InProcessRelay]

    var routingID: String { identity.routingID }

    init(
        relays: [InProcessRelay],
        home: InProcessRelay?,
        alias: String = "Me",
        identity: SoftwareIdentity? = nil,
        connector: (any EndpointConnector)? = nil,
        pinStore: MemoryPinStore? = nil,
        directAckTimeout: Duration = .milliseconds(400)
    ) {
        let identity = identity ?? SoftwareIdentity(alias: alias)
        self.identity = identity
        self.relays = Dictionary(uniqueKeysWithValues: relays.map { ($0.url, $0) })
        let store = ChatStore(database: try! AppDatabase.inMemory())
        self.store = store
        if let home {
            store.setSetting(SettingKey.relayURL, home.url)
        }
        let pins = pinStore ?? home?.pins ?? MemoryPinStore()
        let byURL = self.relays
        let messages = MessageService(
            store: store,
            identity: identity,
            startsDirectListener: false,
            connector: connector ?? WSDialer()
        ) { url, schemeImplicit, keystore in
            TestDevice.makeRelayClient(url: url, schemeImplicit: schemeImplicit, keystore: keystore, relays: byURL, pins: pins)
        }
        messages.directAckTimeout = directAckTimeout
        // Decrypt retries poll fast: the schedule exists to let missing key
        // state arrive, not to slow a test down.
        messages.decryptRetrySchedule = [
            Duration.milliseconds(25), Duration.milliseconds(25),
            Duration.milliseconds(25), Duration.milliseconds(25),
        ]
        self.messages = messages
    }

    /// Becomes the home relay's client for `url`; built outside `@MainActor`
    /// isolation so the factory closure stays plain.
    private static func makeRelayClient(
        url: URL, schemeImplicit: Bool, keystore: @escaping @MainActor () -> any IdentityKeystore,
        relays: [String: InProcessRelay], pins: MemoryPinStore
    ) -> RelayClient {
        if let relay = relays[url.absoluteString] {
            return RelayClient(
                url: url,
                schemeImplicit: schemeImplicit,
                keystore: keystore,
                wire: HubWire(hub: relay.hub),
                http: HubHTTP(services: relay.services),
                pinStore: pins
            )
        }
        return RelayClient(
            url: url, schemeImplicit: schemeImplicit, keystore: keystore,
            wire: OfflineWire(), http: UnreachableHTTP(), pinStore: pins
        )
    }

    func start() {
        messages.startRelay()
    }

    /// Add `other` as a contact, as if their card was scanned.
    func addContact(
        _ other: TestDevice, alias: String? = nil,
        relayURL: String? = nil,
        relays: [String]? = nil,
        caps: [String]? = Capability.current,
        endpoints: [Endpoint] = []
    ) {
        let card = ContactCard(
            pub: other.identity.bundle.base64,
            alias: alias ?? other.identity.alias,
            relay: relayURL ?? other.store.setting(SettingKey.relayURL),
            endpoints: endpoints,
            tailscaleInvite: nil,
            caps: caps,
            relays: relays
        )
        store.addContact(from: card)
    }

    func convID(with other: TestDevice) -> String {
        guard let conv = store.conversation(peerRoutingID: other.routingID) else {
            XCTFail("no conversation with \(other.routingID.prefix(8))")
            return ""
        }
        return conv.id
    }

    /// Incoming messages from `peer` in the thread, by seq.
    func incoming(from peer: TestDevice) -> [Message] {
        let conv = store.conversation(peerRoutingID: peer.routingID)?.id ?? ""
        return allMessages(in: conv).filter { !$0.isOutgoing }
    }

    /// Outgoing messages in the thread with `peer`, by seq.
    func outgoing(to peer: TestDevice) -> [Message] {
        let conv = store.conversation(peerRoutingID: peer.routingID)?.id ?? ""
        return allMessages(in: conv).filter(\.isOutgoing)
    }

    func allMessages(in convID: String) -> [Message] {
        (try? store.database.dbWriter.read { db in
            try Message.filter(Column("conv") == convID).order(Column("seq").asc).fetchAll(db)
        }) ?? []
    }
}

/// HTTP stub for a URL no test relay stands behind.
struct UnreachableHTTP: RelayHTTP {
    struct Unreachable: Error {}
    func register(baseURL: URL, keystore: any IdentityKeystore) async throws { throw Unreachable() }
    func putBlob(baseURL: URL, id: String, data: Data, recipient: IdentityPublicBundle, ttlSeconds: Int?, oneShot: Bool, keystore: any IdentityKeystore, progress: (@Sendable (Int64, Int64) -> Void)?) async throws { throw Unreachable() }
    func getBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws -> Data { throw Unreachable() }
    func ackBlob(baseURL: URL, id: String, keystore: any IdentityKeystore) async throws { throw Unreachable() }
}

// MARK: - Polling helper

/// Poll `condition` on the main actor until it holds or `timeout` elapses.
/// Fails the test (with the label) when the wait runs out.
@MainActor
@discardableResult
func waitUntil(
    timeout: TimeInterval = 8,
    _ what: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if await condition() { return true }
        if Date() >= deadline { break }
        try? await Task.sleep(for: .milliseconds(15))
    }
    XCTFail("timed out after \(timeout)s waiting for: \(what)", file: file, line: line)
    return false
}

// MARK: - Delivery state helper

/// Delivery states only move forward, and a poll can miss an intermediate
/// one (relayReceived and the delivered receipt can both land before the
/// first check). True when `state` has reached `target`.
func reached(_ state: String?, _ target: MessageDeliveryState) -> Bool {
    let order: [MessageDeliveryState] = [.sending, .sent, .delivered, .read]
    guard let state, let current = MessageDeliveryState(rawValue: state),
          let c = order.firstIndex(of: current), let t = order.firstIndex(of: target) else { return false }
    return c >= t
}
