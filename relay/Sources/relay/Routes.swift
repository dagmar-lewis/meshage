import MeshCore
import Foundation
import Logging
import NIOCore
import Vapor

/// Service container shared by routes, the WebSocket hub and the cleanup job.
/// Tests inject doubles through the optional parameters.
struct RelayServices: Sendable {
    let config: RelayConfig
    let logger: Logger
    let inbox: InboxStore
    let blobs: BlobStore
    let registrations: RegistrationStore
    let registerLimiter: RateLimiter
    let blobLimiter: RateLimiter
    let wsMessageLimiter: RateLimiter
    let push: PushNotifying
    let hub: WebSocketHub

    init(
        config: RelayConfig,
        logger: Logger,
        inbox: InboxStore? = nil,
        blobs: BlobStore? = nil,
        registrations: RegistrationStore? = nil,
        registerLimiter: RateLimiter? = nil,
        blobLimiter: RateLimiter? = nil,
        wsMessageLimiter: RateLimiter? = nil,
        push: PushNotifying? = nil
    ) {
        let dataDir = URL(fileURLWithPath: config.dataDir)
        let inbox = inbox ?? InboxStore(dataDir: dataDir)
        let blobs = blobs ?? BlobStore(dataDir: dataDir)
        let registrations = registrations ?? RegistrationStore(dataDir: dataDir)
        let registerLimiter = registerLimiter ?? RateLimiter(perMinute: config.registerBurstPerMinute)
        let blobLimiter = blobLimiter ?? RateLimiter(perMinute: config.blobBurstPerMinute)
        let wsMessageLimiter = wsMessageLimiter ?? RateLimiter(perMinute: config.wsMessageBurstPerMinute)
        let push = push ?? RelayPushHook.make(config: config, logger: logger)
        self.config = config
        self.logger = logger
        self.inbox = inbox
        self.blobs = blobs
        self.registrations = registrations
        self.registerLimiter = registerLimiter
        self.blobLimiter = blobLimiter
        self.wsMessageLimiter = wsMessageLimiter
        self.push = push
        self.hub = WebSocketHub(
            inbox: inbox,
            registrations: registrations,
            limiter: wsMessageLimiter,
            push: push,
            config: config,
            logger: logger
        )
    }
}

/// HTTP surface (PLAN §7): health, signed registration, blob store, WebSocket.
/// All handlers are written against `RelayServices` so they are identical in
/// production and tests.
func routes(_ app: Application, services: RelayServices) throws {
    // MARK: Health

    app.get("health") { _ in
        HealthResponse(ok: true, version: 1)
    }

    // MARK: Registration (PLAN §7: signed registration by identity key)

    app.post("register") { req async throws -> RegisterResponse in
        guard await services.registerLimiter.allow(clientIP(req, config: services.config)) else {
            throw Abort(.tooManyRequests, reason: "registration rate limited")
        }
        let body: RegisterRequestBody
        do {
            body = try req.content.decode(RegisterRequestBody.self)
        } catch {
            throw Abort(.badRequest, reason: "malformed registration payload")
        }
        guard let bundle = IdentityPublicBundle(base64: body.pub),
              let sig = Data(base64Encoded: body.sig),
              !Fingerprint.routingID(for: bundle).isEmpty else {
            throw Abort(.badRequest, reason: "identity bundle malformed")
        }
        // The signature covers the fixed UTF-8 string "register".
        guard bundle.verify(signature: sig, over: Data("register".utf8)) else {
            throw Abort(.badRequest, reason: "signature invalid")
        }
        do {
            let routingID = try await services.registrations.register(bundle)
            return RegisterResponse(ok: true, routingID: routingID)
        } catch {
            throw Abort(.internalServerError, reason: "registration could not be persisted")
        }
    }

    // MARK: Blobs (PLAN §5/§7: opaque encrypted attachments, UUID-addressed, TTL)

    app.get("blob", ":id") { req async throws -> Response in
        let id = req.parameters.get("id") ?? ""
        guard await services.blobLimiter.allow(clientIP(req, config: services.config)) else {
            throw Abort(.tooManyRequests, reason: "blob rate limited")
        }
        do {
            let data = try await services.blobs.get(id: id, ttlDays: services.config.ttlDays)
            var response = Response(status: .ok, body: .init(data: data))
            response.headers.replaceOrAdd(name: .contentType, value: "application/octet-stream")
            return response
        } catch BlobError.invalidID {
            throw Abort(.badRequest, reason: "blob id must be a canonical UUID")
        } catch BlobError.notFound {
            throw Abort(.notFound, reason: "blob absent or expired")
        }
    }

    app.put("blob", ":id") { req async throws -> Response in
        let id = req.parameters.get("id") ?? ""
        guard await services.blobLimiter.allow(clientIP(req, config: services.config)) else {
            throw Abort(.tooManyRequests, reason: "blob rate limited")
        }
        // Signed-identity auth (PLAN §7 abuse controls): X-Chat-Sender carries
        // the identity bundle, X-Chat-Sig signs "PUT:<id>" with its key.
        guard let senderB64 = req.headers.first(name: "X-Chat-Sender"),
              let bundle = IdentityPublicBundle(base64: senderB64),
              let sigB64 = req.headers.first(name: "X-Chat-Sig"),
              let sig = Data(base64Encoded: sigB64),
              !Fingerprint.routingID(for: bundle).isEmpty,
              bundle.verify(signature: sig, over: Data("PUT:\(id)".utf8)) else {
            throw Abort(.unauthorized, reason: "missing or invalid X-Chat-Sender/X-Chat-Sig headers")
        }
        guard await services.registrations.isRegistered(Fingerprint.routingID(for: bundle)) else {
            throw Abort(.forbidden, reason: "sender is not a registered identity")
        }
        // Body collection happens before the handler, capped by
        // `app.routes.defaultMaxBodySize` (raised to the blob limit in
        // entry.swift — Vapor's 16 KiB default 413'd every real photo).
        services.logger.debug("blob PUT: body buffered, max=\(services.config.maxBlobBytes)")
        guard let data = req.body.data.map({ Data($0.readableBytesView) }), !data.isEmpty else {
            throw Abort(.badRequest, reason: "empty blob body")
        }
        do {
            try await services.blobs.put(id: id, data: data, maxBytes: services.config.maxBlobBytes)
            return Response(status: .created)
        } catch BlobError.invalidID {
            throw Abort(.badRequest, reason: "blob id must be a canonical UUID")
        } catch BlobError.tooLarge(let size, let limit) {
            throw Abort(.payloadTooLarge, reason: "blob size \(size) exceeds limit \(limit)")
        }
    }

    // MARK: WebSocket (PLAN §7 relay protocol)

    app.webSocket("ws", maxFrameSize: .init(integerLiteral: services.config.maxMessageBytes)) { req, ws in
        // Server-side heartbeat: WebSocketKit pings at this cadence and closes
        // the connection with 1006 when a pong never arrives (half-open sockets
        // from suspended phones would otherwise be routed to forever).
        if services.config.heartbeatIntervalSeconds > 0 {
            ws.pingInterval = .seconds(Int64(services.config.heartbeatIntervalSeconds))
        }
        let hub = services.hub
        let socket = VaporClientSocket(ws: ws, peer: clientIP(req, config: services.config))
        socket.startConsumer(hub: hub)
        Task { await hub.accept(socket: socket) }
        // Clients send one UTF-8 JSON envelope per TEXT frame; binary frames are
        // accepted too so either framing reaches the hub. Frames flow through
        // the per-connection pump so the hub processes them strictly in order.
        ws.onText { _, text in
            socket.framePump.enqueue(Data(text.utf8))
        }
        ws.onBinary { _, buffer in
            socket.framePump.enqueue(Data(buffer.readableBytesView))
        }
        ws.onClose.whenComplete { _ in
            Task { await socket.close(); await hub.disconnect(socket: socket) }
        }
    }
}

/// Per-connection inbound frame queue. One consumer task hands frames to the
/// hub strictly in order; a connection that outruns the in-flight buffer is
/// closed with a rate error instead of growing memory without bound.
final class FrameChannel: @unchecked Sendable {
    /// Frames awaiting the consumer.
    let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let capacity: Int
    private let lock = NSLock()
    private var inFlight = 0
    private var overflow = false

    init(capacity: Int = 256) {
        self.capacity = capacity
        var continuation: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { continuation = $0 }
        self.continuation = continuation
    }

    var isOverflowed: Bool {
        lock.lock(); defer { lock.unlock() }
        return overflow
    }

    func enqueue(_ frame: Data) {
        lock.lock()
        guard !overflow else { lock.unlock(); return }
        inFlight += 1
        if inFlight > capacity {
            overflow = true
            lock.unlock()
            continuation.finish()
            return
        }
        lock.unlock()
        continuation.yield(frame)
    }

    /// Called by the consumer once a frame has been handled.
    func processed() {
        lock.lock(); inFlight -= 1; lock.unlock()
    }

    /// End the stream (connection closed).
    func finish() {
        continuation.finish()
    }
}

enum VaporSocketError: Error {
    case writeTimeout
}

/// Adapts a Vapor `WebSocket` to the hub's transport-agnostic `ClientSocket`.
final class VaporClientSocket: ClientSocket, @unchecked Sendable {
    let connectionID = UUID().uuidString
    let peer: String
    let framePump = FrameChannel()

    private let ws: WebSocket
    private var consumer: Task<Void, Never>?

    init(ws: WebSocket, peer: String) {
        self.ws = ws
        self.peer = peer
    }

    /// Start the ordered frame consumer (once, from the route handler).
    func startConsumer(hub: WebSocketHub) {
        consumer = Task { [hub, pump = framePump, weak self] in
            guard let socket = self else { return }
            for await frame in pump.stream {
                if pump.isOverflowed { break }
                await hub.handleFrame(frame, from: socket)
                pump.processed()
            }
            if pump.isOverflowed {
                try? await socket.send(RelayErrorFrame.rate.frame(detail: "inbound buffer exceeded").encoded())
                await socket.close()
                await hub.disconnect(socket: socket)
            }
        }
    }

    /// Send and await write completion, bounded by an event-loop timeout —
    /// `promise: nil` meant routing never learned a socket had died.
    func send(_ data: Data) async throws {
        let promise = ws.eventLoop.makePromise(of: Void.self)
        let timeout = ws.eventLoop.scheduleTask(in: .seconds(10)) {
            promise.fail(VaporSocketError.writeTimeout)
        }
        promise.futureResult.whenComplete { _ in timeout.cancel() }
        ws.send(data, promise: promise)
        try await promise.futureResult.get()
    }

    func close() async {
        framePump.finish()
        consumer?.cancel()
        try? await ws.close()
    }
}

// MARK: Response / request bodies

struct HealthResponse: Content {
    let ok: Bool
    let version: Int
}

struct RegisterRequestBody: Codable {
    let pub: String
    let sig: String
}

struct RegisterResponse: Content {
    let ok: Bool
    let routingID: String
}

// MARK: Client IP resolution (PLAN-v5 §5.3)

/// Resolve the real client IP. When the TCP peer is a trusted proxy (loopback
/// and private ranges by default, plus `RELAY_TRUSTED_PROXIES` prefixes), the
/// `X-Forwarded-For` first hop is honored — without this, every client behind
/// Caddy or Funnel shares one rate-limit identity.
func clientIP(_ req: Request, config: RelayConfig) -> String {
    let remote = req.remoteAddress?.ipAddress ?? "unknown"
    guard isTrustedProxy(remote, config) else { return remote }
    if let forwarded = req.headers.first(name: "X-Forwarded-For") {
        let first = forwarded.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if !first.isEmpty { return first }
    }
    return remote
}

/// True when `ip` is an address whose XFF header may be trusted: loopback,
/// RFC1918/private ranges, IPv6 ULA/link-local, or a configured prefix.
func isTrustedProxy(_ ip: String, _ config: RelayConfig) -> Bool {
    guard ip != "unknown" else { return false }
    if ip == "::1" || ip.hasPrefix("127.") || ip == "fe80::1" || ip.hasPrefix("fe80:") { return true }
    if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("169.254.") { return true }
    // IPv6 unique-local fc00::/7.
    if ip.hasPrefix("fc") || ip.hasPrefix("fd") { return true }
    // 172.16.0.0/12 (172.16–172.31).
    let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 4, parts[0] == "172",
       let second = Int(parts[1]), (16...31).contains(second) {
        return true
    }
    for prefix in config.trustedProxyPrefixes where !prefix.isEmpty && ip.hasPrefix(prefix) {
        return true
    }
    return false
}
