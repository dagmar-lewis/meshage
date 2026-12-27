import Foundation
import MeshCore
import NIOCore
import RelayCore
import Vapor

/// Signed HTTP fallback API for clients on networks that block WebSockets or
/// for lightweight integrations (web/desktop, widgets, scripts). It reuses the
/// exact same hub routing, quotas, store-first delivery, pushes and status as
/// the WebSocket protocol.
///
/// Auth headers on every request:
///   X-Chat-Sender    identity bundle, base64
///   X-Chat-Sig       ECDSA-P256 DER signature over the canonical string below
///   X-Chat-Timestamp milliseconds since epoch (must be within ±5 min)
///   X-Chat-Nonce     unique per request (8...128 chars; replay-cached)
///
/// Canonical signed string:
///   HTTP:<METHOD>:<path-with-query>:<timestamp-ms>:<nonce>:<sha256hex(body)>
///
/// Endpoints:
///   POST /api/send     body = signed envelope JSON            -> {ok,id,queued}
///   GET  /api/inbox    ?limit=&cursor=                         -> {envelopes,nextCursor,remaining}
///   POST /api/ack      {"ids":[...]}                           -> {ok,acked}
///   POST /api/status   {"ids":[...]}                           -> {results:[...]}
func registerHTTPAPI(_ app: Application, services: RelayServices) throws {
    app.on(.POST, "api", "send", body: .collect(maxSize: "2mb")) { req async throws -> Response in
        services.metrics.increment(.httpRequests)
        let body = req.body.data.map { Data($0.readableBytesView) } ?? Data()
        let routingID = try await apiAuthorize(req, body: body, method: "POST", services: services)
        guard body.count <= services.config.maxMessageBytes else {
            throw Abort(.payloadTooLarge, reason: "envelope exceeds RELAY_MAX_MESSAGE_BYTES")
        }
        guard let envelope = try? Envelope.decode(body) else {
            throw Abort(.badRequest, reason: "body is not a signed envelope")
        }
        let peer = clientIP(req, config: services.config)
        let frames = await services.hub.handleHTTPEnvelope(body, routingID: routingID, peer: peer)
        var received = false
        var failure: RelayErrorNotice?
        for frame in frames {
            guard let decoded = try? RelayFrame.decode(frame) else { continue }
            switch decoded {
            case let .received(id) where id == envelope.id:
                received = true
            case let .error(notice) where notice.ref == envelope.id || notice.ref == nil:
                failure = notice
            default:
                break
            }
        }
        if let failure {
            throw apiAbort(for: failure)
        }
        guard received else {
            throw Abort(.internalServerError, reason: "relay did not confirm the envelope")
        }
        return try json(APISendResponse(ok: true, id: envelope.id, queued: true))
    }

    app.get("api", "inbox") { req async throws -> Response in
        services.metrics.increment(.httpRequests)
        let routingID = try await apiAuthorize(req, body: Data(), method: "GET", services: services)
        let rawLimit = req.query[Int.self, at: "limit"] ?? 100
        let limit = max(1, min(rawLimit, 500))
        let cursor = req.query[String.self, at: "cursor"]
        let page: InboxPage?
        do {
            page = try await services.hub.httpFetchPage(routingID: routingID, limit: limit, cursor: cursor)
        } catch {
            throw Abort(.internalServerError, reason: "could not read the inbox")
        }
        guard let page else {
            throw Abort(.tooManyRequests, reason: "fetch rate limited")
        }
        services.metrics.increment(.envelopesFetched, Int64(page.envelopes.count))
        if let age = page.oldestAgeMs {
            services.metrics.observe(.queueAge, seconds: Double(age) / 1000.0)
        }
        return try json(APIInboxResponse(
            envelopes: page.envelopes,
            nextCursor: page.nextCursor,
            remaining: page.remaining
        ))
    }

    app.on(.POST, "api", "ack", body: .collect(maxSize: "1mb")) { req async throws -> Response in
        services.metrics.increment(.httpRequests)
        let body = req.body.data.map { Data($0.readableBytesView) } ?? Data()
        let routingID = try await apiAuthorize(req, body: body, method: "POST", services: services)
        let request: RelayAck
        do {
            request = try JSONDecoder().decode(RelayAck.self, from: body)
        } catch {
            throw Abort(.badRequest, reason: "body must be {\"ids\":[...]}")
        }
        let ids = Array(request.ids.prefix(5_000))
        let acked = await services.hub.httpAck(routingID: routingID, ids: ids)
        return try json(APIAckResponse(ok: true, acked: acked))
    }

    app.on(.POST, "api", "status", body: .collect(maxSize: "1mb")) { req async throws -> Response in
        services.metrics.increment(.httpRequests)
        let body = req.body.data.map { Data($0.readableBytesView) } ?? Data()
        let routingID = try await apiAuthorize(req, body: body, method: "POST", services: services)
        let request: RelayStatusRequest
        do {
            request = try JSONDecoder().decode(RelayStatusRequest.self, from: body)
        } catch {
            throw Abort(.badRequest, reason: "body must be {\"ids\":[...]}")
        }
        let results = await services.hub.httpStatus(routingID: routingID, ids: Array(request.ids.prefix(500)))
        return try json(RelayStatusResults(results: results))
    }
}

// MARK: - Auth

private func apiAuthorize(_ req: Request, body: Data, method: String, services: RelayServices) async throws -> String {
    guard let senderB64 = req.headers.first(name: "X-Chat-Sender"),
          let bundle = IdentityPublicBundle(base64: senderB64),
          let sigB64 = req.headers.first(name: "X-Chat-Sig"),
          let sig = Data(base64Encoded: sigB64),
          let tsString = req.headers.first(name: "X-Chat-Timestamp"),
          let timestamp = Int64(tsString),
          let nonce = req.headers.first(name: "X-Chat-Nonce"),
          nonce.count >= 8, nonce.count <= 128 else {
        services.metrics.increment(.httpAuthFailures)
        services.metrics.reject(.httpAuth)
        throw Abort(.unauthorized, reason: "missing or malformed signed HTTP headers")
    }
    let routingID = Fingerprint.routingID(for: bundle)
    guard RoutingID.isValid(routingID) else {
        services.metrics.increment(.httpAuthFailures)
        services.metrics.reject(.httpAuth)
        throw Abort(.unauthorized, reason: "malformed sender bundle")
    }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    guard abs(nowMs - timestamp) <= 300_000 else {
        services.metrics.increment(.httpAuthFailures)
        services.metrics.reject(.httpAuth)
        throw Abort(.unauthorized, reason: "X-Chat-Timestamp outside the ±5 minute window")
    }
    let pathAndQuery = req.url.string
    let bodyHash = Hashing.sha256Hex(body)
    let canonical = "HTTP:\(method):\(pathAndQuery):\(timestamp):\(nonce):\(bodyHash)"
    guard bundle.verify(signature: sig, over: Data(canonical.utf8)) else {
        services.metrics.increment(.httpAuthFailures)
        services.metrics.reject(.httpAuth)
        throw Abort(.unauthorized, reason: "invalid HTTP request signature")
    }
    guard await services.httpNonces.accept(identity: routingID, nonce: nonce, now: Date()) else {
        services.metrics.increment(.httpAuthFailures)
        services.metrics.reject(.httpAuth)
        throw Abort(.unauthorized, reason: "replayed X-Chat-Nonce")
    }
    if await services.blocklist.isBanned(routingID) {
        throw Abort(.forbidden, reason: "this identity is banned")
    }
    // Implicit registration mirrors the WebSocket hello: any holder of the
    // key can register, so a fresh client can use the HTTP API immediately.
    _ = try? await services.registrations.register(bundle)
    return routingID
}

private func apiAbort(for notice: RelayErrorNotice) -> Abort {
    let status: HTTPResponseStatus
    switch notice.knownCode {
    case .auth, .pow: status = .unauthorized
    case .tooLarge: status = .payloadTooLarge
    case .rate: status = .tooManyRequests
    case .quota: status = .insufficientStorage
    default: status = .badRequest
    }
    var reason = notice.detail ?? notice.code
    if let retry = notice.retryAfterMs { reason += " (retryAfterMs=\(retry))" }
    return Abort(status, reason: reason)
}

// MARK: - Response bodies

struct APISendResponse: Codable {
    let ok: Bool
    let id: String
    let queued: Bool
}

struct APIInboxResponse: Codable {
    let envelopes: [Envelope]
    let nextCursor: String?
    let remaining: Int
}

struct APIAckResponse: Codable {
    let ok: Bool
    let acked: Int
}
