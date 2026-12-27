import Foundation
import MeshCore
import NIOCore
import NIOHTTP1
import WebSocketKit

/// Envelope id → send-start correlation shared by every client in a run, so
/// the RECEIVING side can observe end-to-end latency (PLAN-v5 §5.7 S2). The
/// relay never reveals this — the load generator simply shares one process.
final class SendClock: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [String: ContinuousClock.Instant] = [:]

    func mark(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        starts[id] = ContinuousClock.now
    }

    /// Take the send-start for `id` and return the elapsed seconds (nil when
    /// this process never sent it).
    func take(_ id: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return starts.removeValue(forKey: id).map { elapsed(since: $0) }
    }

    /// Starts with no matching delivery yet — in flight or lost.
    var outstanding: Int {
        lock.lock(); defer { lock.unlock() }
        return starts.count
    }
}

/// Wire-level settings shared by every virtual client.
struct WireConfig {
    let url: String
    let maxFrameSize: Int
    let fetchLimit: Int
    let persistDelayMs: Int
    let timeout: Duration
    let eventLoopGroup: any EventLoopGroup

    /// Per-client simulated source IP (`X-Forwarded-For`). The relay honours
    /// XFF from trusted-proxy peers (loopback/private — `isTrustedProxy`), so
    /// one virtual client = one per-IP rate bucket, which is the deployment
    /// reality (many people behind Caddy/Funnel) rather than 10,000 people
    /// sharing one house.
    func headers(index: Int, xff: XFFMode, clients: Int) -> HTTPHeaders {
        let useXFF: Bool
        switch xff {
        case .off: useXFF = false
        case .on: useXFF = true
        case .auto: useXFF = clients > 1
        }
        guard useXFF else { return HTTPHeaders() }
        return HTTPHeaders([("X-Forwarded-For", "10.\((index >> 8) & 0xFF).\(index & 0xFF).1")])
    }
}

/// One virtual relay client: a real `SoftwareIdentityKeystore`, one WebSocket
/// to `/ws`, and the whole hub protocol — challenge → signed hello (solving
/// proof of work when the challenge demands it) → welcome/notify → paging
/// `relayFetch` on connect → batched `relayAck` after a configurable persist
/// delay → signed routed `.msg` sends measured until `relayReceived`.
final class VirtualClient: @unchecked Sendable {
    enum Phase: Equatable {
        case connecting
        case challenging
        case authenticated
        case closed
    }

    // MARK: Identity

    let keystore: SoftwareIdentityKeystore
    let bundle: IdentityPublicBundle
    let routingID: String
    let index: Int

    // MARK: Wiring

    private let wire: WireConfig
    private let stats: RunStats
    private let e2e: SendClock
    private var receiveTask: Task<Void, Never>?
    private var ackTask: Task<Void, Never>?
    private var writerTask: Task<Void, Never>?

    // MARK: Connection state (lock-guarded)

    private let lock = NSLock()
    private var socket: WebSocket?
    private var frames: AsyncStream<Data>.Continuation?
    private var stream: AsyncStream<Data>?
    private var phase: Phase = .connecting
    private var connectStart = ContinuousClock.now
    /// The relay's challenge — echoed signed in the hello, PoW-bound to it.
    private var challengeNonce: Data?
    private(set) var challengeWasSigned = false
    private(set) var relayFingerprint = ""
    /// Envelope id → send start; `relayReceived` closes the measurement.
    private var pendingSends: [String: ContinuousClock.Instant] = [:]
    /// Delivered mail (fetch pages + live pushes), with duplicate detection.
    private var receivedCounts: [String: Int] = [:]
    /// Delivered but not yet acked.
    private var unacked: Set<String> = []
    private var pendingAcks: [String] = []
    /// Outbound control frames (hello, relayFetch, relayAck), written by ONE
    /// serial writer task — the app sends from a single path, and a
    /// verification fetch racing its own ack would re-deliver the inbox head.
    private var outbox: [Data] = []
    /// True when the last from-nil fetch returned `remaining: 0` and nothing
    /// is awaiting an ack — the client's inbox is fully drained.
    private var drained = false
    private var needsVerificationFetch = false
    private var lastFetchWasFromNil = false
    private var holdingAcks = false
    private(set) var lastNotifyPending: Int?
    /// Which connect attempt owns the current socket. websocket-kit's
    /// `close()` future resolves when the close FRAME is sent, but `onClose`
    /// (the channel closeFuture) completes later — so a PREVIOUS socket's
    /// close event can land inside the next connect's window. Stale events
    /// from an older generation must never end a live client.
    private var generation = 0
    /// Who set `.closed` last — failure diagnostics.
    private var closeReason = "-"
    /// Recent protocol events, for failure diagnostics. Its own lock: note()
    /// is called from inside `lock.withLock` blocks, and NSLock is not
    /// recursive.
    private let eventsLock = NSLock()
    private var events: [String] = []

    private func note(_ event: String) {
        eventsLock.lock(); defer { eventsLock.unlock() }
        if events.count > 24 { events.removeFirst(events.count - 24) }
        events.append(event)
    }

    init(index: Int, keystore: SoftwareIdentityKeystore = SoftwareIdentityKeystore(), wire: WireConfig, stats: RunStats, e2e: SendClock) {
        self.index = index
        self.keystore = keystore
        self.bundle = keystore.publicBundle
        self.routingID = Fingerprint.routingID(for: keystore.publicBundle)
        self.wire = wire
        self.stats = stats
        self.e2e = e2e
    }

    // MARK: Observing (for scenario summaries)

    var isAuthenticated: Bool {
        lock.lock(); defer { lock.unlock() }
        return phase == .authenticated
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return phase == .closed
    }

    /// Sends with no `relayReceived` (and no error) yet.
    var outstandingSends: Int {
        lock.lock(); defer { lock.unlock() }
        return pendingSends.count
    }

    /// Per-envelope receipt counts (S4 exactly-once-or-more verification).
    var receipts: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return receivedCounts
    }

    var ackedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return receivedCounts.count - unacked.count
    }

    var isDrained: Bool {
        lock.lock(); defer { lock.unlock() }
        return drained && unacked.isEmpty && pendingAcks.isEmpty
    }

    /// One-line state for failure diagnostics.
    var debugState: String {
        let events: [String] = eventsLock.withLock { self.events }
        return lock.withLock {
            let receipts = receivedCounts.values.sorted().reversed().prefix(3).map(String.init)
            return "phase=\(phase) reason=\(closeReason) drained=\(drained) unacked=\(unacked.count) pendingAcks=\(pendingAcks.count)"
                + " verifyFetch=\(needsVerificationFetch) notify=\(lastNotifyPending.map(String.init) ?? "-")"
                + " receipts=\(receipts.joined(separator: "/")) outbox=\(outbox.count)"
                + " events=[\(events.joined(separator: " | "))]"
        }
    }

    // MARK: Connect + handshake (PLAN-v5 §3)

    /// Dial `/ws`, answer the challenge with a signed hello (solving PoW when
    /// demanded), and wait for `relayWelcome`. Throws on timeout or failure —
    /// callers count per-client connect failures.
    func connect(xff: XFFMode, clients: Int) async throws {
        // Kill the previous connection's loops and drop any frames queued for
        // a dead socket — stale control frames on the new socket would be
        // answered with `auth` errors (a fetch pre-auth) or worse.
        receiveTask?.cancel()
        ackTask?.cancel()
        writerTask?.cancel()
        let generation: Int = lock.withLock {
            generation += 1
            connectStart = ContinuousClock.now
            phase = .connecting
            outbox.removeAll()
            note("connect gen=\(generation)")
            return generation
        }
        let group = wire.eventLoopGroup
        let upgraded = group.next().makePromise(of: WebSocket.self)
        // Connect + handshake deadline, mirroring the relay's own write-timeout
        // pattern (schedule a task that fails the promise, cancel on settle).
        let watchdog = group.next().scheduleTask(in: TimeAmount(wire.timeout)) { [weak self] in
            guard let self else { return }
            let unsettled: Bool = self.lock.withLock {
                guard self.generation == generation else { return false }
                if self.phase == .connecting || self.phase == .challenging {
                    self.phase = .closed
                    self.closeReason = "watchdog"
                    self.note("watchdog-fired")
                    return true
                }
                return false
            }
            if unsettled { upgraded.fail(ClientError.connectTimeout) }
        }
        WebSocket.connect(
            to: wire.url,
            headers: wire.headers(index: index, xff: xff, clients: clients),
            configuration: .init(maxFrameSize: wire.maxFrameSize),
            on: group
        ) { [weak self] socket in
            guard let self else {
                upgraded.fail(ClientError.aborted)
                return
            }
            // Handlers must be in place before the socket is handed over, so
            // the challenge (which can arrive with the upgrade) is never lost.
            let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
            socket.onText { _, text in continuation.yield(Data(text.utf8)) }
            socket.onBinary { _, buffer in continuation.yield(Data(buffer.readableBytesView)) }
            socket.onClose.whenComplete { [weak self] _ in
                continuation.finish()
                // Only the close of THIS connection's socket ends the client —
                // a previous socket's late close must not.
                self?.markClosedIfCurrent(socket: socket, generation: generation, reason: "onClose")
            }
            self.install(socket: socket, stream: stream, continuation: continuation)
            upgraded.succeed(socket)
        }.cascadeFailure(to: upgraded)
        _ = try await upgraded.futureResult.get()
        watchdog.cancel()
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        ackTask = Task { [weak self] in await self?.ackPump() }
        writerTask = Task { [weak self] in await self?.writerLoop() }
        let authed = await pollUntil(timeout: wire.timeout) { [weak self] in
            guard let self, self.isAuthenticated || self.isClosed else { return false }
            return true
        }
        _ = authed
        guard isAuthenticated else {
            if isClosed { throw ClientError.connectFailed }
            throw ClientError.handshakeTimeout
        }
    }

    private func install(socket: WebSocket, stream: AsyncStream<Data>, continuation: AsyncStream<Data>.Continuation) {
        lock.lock(); defer { lock.unlock() }
        self.socket = socket
        self.stream = stream
        self.frames = continuation
    }

    private func markClosed(_ reason: String) {
        lock.lock(); defer { lock.unlock() }
        phase = .closed
        closeReason = reason
    }

    /// `markClosed`, but only when `socket` is the one currently installed
    /// for `generation` — a stale socket's close event must not kill a live
    /// (re)connect.
    private func markClosedIfCurrent(socket: WebSocket, generation gen: Int, reason: String) {
        let isCurrent: Bool = lock.withLock { self.socket === socket && self.generation == gen }
        if isCurrent { markClosed(reason) }
    }

    // MARK: Receive loop

    private func receiveLoop() async {
        let incoming = lock.withLock { stream }
        guard let incoming else { return }
        // One JSON frame per WebSocket message; hub dispatch order is
        // envelopes first, relay control frames second (WebSocketHub).
        for await data in incoming {
            if let envelope = try? Envelope.decode(data) {
                handle(envelope)
            } else if let frame = try? RelayFrame.decode(data) {
                handle(frame)
            } else {
                stats.add("undecodableFrames")
            }
        }
    }

    private func handle(_ envelope: Envelope) {
        switch envelope.type {
        case .hello:
            answerChallenge(envelope)
        case .fetch:
            break // legacy "done" sentinel — this client only uses relayFetch
        case .msg, .chunk, .endpoints, .call, .receipt, .typing:
            recordInbound(envelope)
        case .ack:
            break // routed acks are direct-transport-only; not sent by us
        case .unknown:
            stats.add("unknownEnvelopeType")
        }
    }

    /// Challenge → signed hello. The signature covers the echoed nonce
    /// (possession of the identity key); proof of work is bound to this
    /// connection's challenge and to our bundle, so it is neither replayable
    /// nor precomputable.
    private func answerChallenge(_ challenge: Envelope) {
        guard let nonce = challenge.body else {
            stats.add("challengeWithoutNonce")
            markClosed("challengeWithoutNonce")
            return
        }
        lock.withLock {
            challengeNonce = nonce
            challengeWasSigned = challenge.sig != nil
            relayFingerprint = challenge.senderBundle?.displayFingerprint ?? ""
        }
        note("challenge pow=\(challenge.pow ?? 0) nonce=\(nonce.prefix(8))")
        if let fingerprint = challenge.senderBundle?.fingerprint, challenge.sig != nil {
            // TOFU verification: the challenge is signed by the relay identity.
            guard challenge.verifySignature(), !fingerprint.isEmpty else {
                stats.add("challengeSignatureInvalid")
                markClosed("challengeSignatureInvalid")
                return
            }
        }
        var powNonce: Data?
        if let difficulty = challenge.pow, difficulty > 0 {
            do {
                powNonce = try ProofOfWork.solve(
                    challenge: nonce,
                    subject: RelayHandshake.powSubject(for: bundle),
                    difficulty: difficulty
                )
            } catch {
                stats.add("powSolveFailed")
                markClosed("powSolveFailed")
                return
            }
        }
        var hello = RelayHandshake.hello(nonce: nonce, sender: bundle, powNonce: powNonce)
        do {
            try hello.sign(with: keystore)
        } catch {
            stats.add("helloSignFailed")
            markClosed("helloSignFailed")
            return
        }
        lock.withLock { phase = .challenging }
        guard let data = try? hello.encoded() else {
            stats.add("helloEncodeFailed")
            markClosed("helloEncodeFailed")
            return
        }
        note("enq:hello")
        enqueueOut(data)
    }

    /// Mail delivered to us — a fetch page or a live push. Dedupe by id, ack
    /// after the persist delay (PLAN-v5 §4.2: ack only after persisting; the
    /// load generator's "persist" is the delay itself).
    private func recordInbound(_ envelope: Envelope) {
        let id = envelope.id
        lock.lock()
        let seen = receivedCounts[id] ?? 0
        receivedCounts[id] = seen + 1
        if seen == 0 {
            unacked.insert(id)
            pendingAcks.append(id)
            if drained {
                drained = false
                needsVerificationFetch = true
            }
        } else {
            stats.add("duplicateDeliveries")
        }
        lock.unlock()
        // End-to-end latency when a sibling client in this run sent it.
        if let seconds = e2e.take(id) {
            stats.observe("endToEnd", seconds: seconds)
        }
    }

    private func handle(_ frame: RelayFrame) {
        switch frame {
        case .welcome:
            lock.withLock { phase = .authenticated }
            note("welcome")
            stats.observe("connect", seconds: elapsed(since: connectStart))
            // Catch-up: page the inbox from the start (PLAN-v5 §4.3).
            sendRelayFetch(cursor: nil)

        case .notify(let pending):
            note("notify=\(pending)")
            lock.withLock { lastNotifyPending = pending }

        case .received(let id):
            let start = lock.withLock { pendingSends.removeValue(forKey: id) }
            if let start {
                stats.add("sendConfirmed")
                stats.observe("relayReceived", seconds: elapsed(since: start))
            } else {
                stats.add("unexpectedRelayReceived")
            }

        case .error(let notice):
            note("err:\(notice.code) ref=\(notice.ref?.prefix(8) ?? "-")")
            stats.add("error.\(notice.code)")
            if notice.knownCode == .rate {
                stats.add("rateErrors")
            } else {
                stats.add("nonRateErrors")
            }
            if let ref = notice.ref {
                // The send this error applies to is resolved (rejected).
                _ = lock.withLock { pendingSends.removeValue(forKey: ref) }
            }

        case .fetched(let remaining, let cursor):
            note("fetched rem=\(remaining)")
            if remaining > 0 {
                sendRelayFetch(cursor: cursor)
            } else {
                let clean = lock.withLock { () -> Bool in
                    lastFetchWasFromNil = false
                    if unacked.isEmpty && pendingAcks.isEmpty {
                        drained = true
                        return true
                    }
                    // Mail still awaiting its ack: verify with a fresh fetch
                    // once the pump flushes.
                    needsVerificationFetch = true
                    return false
                }
                if clean { stats.add("drainedClients") }
            }

        case .pong, .ping:
            break
        case .ack, .block, .unblock, .pushToken, .ephemeral, .fetch,
             .status, .statusResult, .batch, .allow, .unallow, .pushPrefs, .report, .reportAck:
            break // client-to-relay only (or not exercised by the load generator)
        }
    }

    // MARK: Sending

    /// Build, sign and send one routed `.msg` envelope (one TEXT frame). The
    /// body is random bytes — opaque ciphertext-shaped load. Latency is
    /// measured from here until `relayReceived(id:)`.
    func send(to recipient: IdentityPublicBundle, bodyBytes: Int) async throws {
        var envelope = Envelope(
            type: .msg,
            to: recipient.base64,
            conv: UUID().uuidString,
            ts: Int(Date().timeIntervalSince1970 * 1000),
            sender: bundle.base64,
            body: randomBytes(count: bodyBytes)
        )
        try envelope.sign(with: keystore)
        let data = try envelope.encoded()
        e2e.mark(envelope.id)
        lock.withLock {
            pendingSends[envelope.id] = ContinuousClock.now
        }
        stats.add("sendAttempts")
        try await write(data)
    }

    /// One serialized write with a deadline — fire-and-forget writes hid dead
    /// sockets from the relay, so the generator holds itself to the same
    /// completion discipline (see `VaporClientSocket.send`).
    private func write(_ data: Data) async throws {
        let current = lock.withLock { socket }
        guard let current else { throw ClientError.notConnected }
        let promise = current.eventLoop.makePromise(of: Void.self)
        let timeout = current.eventLoop.scheduleTask(in: TimeAmount(wire.timeout)) {
            promise.fail(ClientError.writeTimeout)
        }
        promise.futureResult.whenComplete { _ in timeout.cancel() }
        current.send(String(decoding: data, as: UTF8.self), promise: promise)
        try await promise.futureResult.get()
    }

    private func sendRelayFetch(cursor: String?) {
        let frame = RelayFrame.fetch(RelayFetchRequest(limit: wire.fetchLimit, cursor: cursor))
        lock.withLock { lastFetchWasFromNil = (cursor == nil) }
        guard let data = try? frame.encoded() else { return }
        enqueueOut(data)
    }

    private func sendRelayAck(_ ids: [String]) {
        guard let data = try? RelayFrame.ack(ids: ids).encoded() else { return }
        enqueueOut(data)
    }

    /// Queue a control frame for the serial writer (ack ordering is load-bearing:
    /// a fetch that outruns its own ack re-delivers the inbox head).
    private func enqueueOut(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        outbox.append(data)
    }

    /// The one writer task: pops queued control frames in order onto the
    /// current socket. Failed writes are counted, not fatal — the scenario's
    /// deadlines catch a wedged connection.
    private func writerLoop() async {
        while !isClosed {
            let next: Data? = lock.withLock { outbox.isEmpty ? nil : outbox.removeFirst() }
            if let next {
                do {
                    try await write(next)
                    note("sent:\(next.prefix(24))")
                } catch {
                    stats.add("controlWriteFailures")
                    note("writeFail")
                }
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    // MARK: Ack pump

    /// Flush delivered-but-unacked mail in batches after the persist delay.
    /// Also re-fetches when mail arrived after a clean drain, so `isDrained`
    /// can never go stale.
    private func ackPump() async {
        while !isClosed {
            try? await Task.sleep(for: .milliseconds(max(wire.persistDelayMs, 25)))
            let batch: [String] = lock.withLock {
                guard !holdingAcks else { return [] }
                let batch = pendingAcks
                pendingAcks = []
                for id in batch { unacked.remove(id) }
                return batch
            }
            if !batch.isEmpty { sendRelayAck(batch) }
            let refetch: Bool = lock.withLock {
                let ready = needsVerificationFetch && unacked.isEmpty && pendingAcks.isEmpty
                if ready { needsVerificationFetch = false }
                return ready
            }
            if refetch { sendRelayFetch(cursor: nil) }
        }
    }

    /// Suppress acks (a client that received mail but died before acking —
    /// the reconnect-storm shape, where mail is drained after reconnecting).
    func holdAcks(_ hold: Bool) {
        lock.withLock { holdingAcks = hold }
    }

    /// Page the inbox until `relayFetched` reports nothing left and every
    /// delivered envelope is acked.
    func drain(within seconds: Double) async -> Bool {
        sendRelayFetch(cursor: nil)
        return await pollUntil(timeout: .seconds(seconds), interval: .milliseconds(25)) { [weak self] in
            self?.isDrained ?? true
        }
    }

    // MARK: Teardown

    func close() async {
        let (current, continuation) = lock.withLock { (socket, frames) }
        continuation?.finish()
        receiveTask?.cancel()
        ackTask?.cancel()
        writerTask?.cancel()
        try? await current?.close()
        markClosed("close()")
    }
}

enum ClientError: Error {
    case connectTimeout
    case handshakeTimeout
    case connectFailed
    case notConnected
    case writeTimeout
    case aborted
}
