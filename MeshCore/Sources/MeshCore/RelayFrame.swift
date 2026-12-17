import Foundation

/// Relay-only control frames (PLAN-v5 §4.3): JSON objects with a single
/// `relay…` key, distinct from MeshCore envelopes so clients and relays can
/// tell them apart without trying both codecs blindly.
///
/// The set is additive and version-free: old clients already tolerate unknown
/// JSON frames on the relay socket (their receive loops treat undecodable
/// frames as per-request errors), and a new client that connects to an old
/// relay simply never receives the new frames and falls back to v1 behavior.
public enum RelayFrame: Equatable, Sendable {
    /// Relay → app, immediately after a valid signed hello. Confirms the
    /// connection, advertises server heartbeat cadence, server time (call
    /// staleness checks), and feature flags.
    case welcome(RelayWelcome)
    /// Relay → app: the envelope with this id is durably queued (store-first
    /// delivery, PLAN-v5 §4.2). This — not the socket write — is "sent".
    case received(id: String)
    /// Relay → app: a per-request error; `ref` names the envelope it applies
    /// to and `retryAfterMs` advises the sender's next retry.
    case error(RelayErrorNotice)
    /// Relay → app: queued mail is waiting (sent after `welcome` and when a
    /// live push to this client failed so the inbox holds the envelope).
    case notify(pending: Int)
    /// Relay → app: end of a fetch page; `remaining` is what is still queued.
    case fetched(remaining: Int)
    /// App → relay: pull queued envelopes (paginated; `cursor` reserved).
    case fetch(RelayFetchRequest)
    /// App → relay: delete queued envelopes by id (batched ack).
    case ack(ids: [String])
    /// App → relay: bind an APNs/PushKit token to the *authenticated* identity.
    case pushToken(RelayPushToken)
    /// App ↔ relay: application-level liveness probes. `URLSessionWebSocketTask`
    /// surfaces server ping frames without an app callback, so the app needs
    /// its own ping it can await; the relay answers `pong` and also tracks it.
    case ping
    case pong
}

/// `relayWelcome` payload.
public struct RelayWelcome: Codable, Equatable, Sendable {
    /// Server ping cadence in ms (0 = server heartbeat off). The client should
    /// send its own `relayPing` at roughly this interval.
    public var heartbeatIntervalMs: Int
    /// Server wall-clock at welcome, ms since epoch — clients use it to correct
    /// device-clock skew for call-staleness checks instead of trusting `ts`.
    public var serverTimeMs: Int64
    /// Feature flags: "push" (a push gateway is wired), "turn" (ICE servers
    /// below include TURN), "pagination" (relayFetch cursors honored).
    public var features: [String]
    /// ICE server URLs (stun:/turn:/turns:) with credentials embedded as
    /// `turn:<host>:<port>?credential=<u>:<p>` fragments are NOT used — the
    /// full form is `iceServers` entries of `url` + optional `username`/`credential`
    /// (time-limited TURN REST credentials, PLAN-v5 §6.5).
    public var iceServers: [RelayICEServer]?

    public init(heartbeatIntervalMs: Int, serverTimeMs: Int64, features: [String], iceServers: [RelayICEServer]? = nil) {
        self.heartbeatIntervalMs = heartbeatIntervalMs
        self.serverTimeMs = serverTimeMs
        self.features = features
        self.iceServers = iceServers
    }
}

/// One ICE server in `RelayWelcome`. Mirrors what WebRTC clients expect:
/// urls plus optional time-limited credentials.
public struct RelayICEServer: Codable, Equatable, Sendable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

/// `relayError` payload. Wire shape is FLAT and backwards compatible with the
/// pre-v5 relay: `{"relayError": "<code>", "ref": "<id>", "detail": "...",
/// "retryAfterMs": 30000}` — old parsers that read `relayError` + `detail`
/// keep working; the frame now also carries `ref` and `retryAfterMs`.
public struct RelayErrorNotice: Codable, Equatable, Sendable {
    public enum Code: String, Codable, Sendable, CaseIterable {
        case auth
        case badEnvelope = "bad-envelope"
        case badSignature = "bad-sig"
        case badRecipient = "bad-recipient"
        case unsupportedType = "unsupported-type"
        case quota
        /// Rate limited — always retryable after `retryAfterMs`.
        case rate
        case tooLarge = "too-large"
        case alreadyAuthed = "already-authed"
    }

    public var code: String
    /// Envelope id the error applies to (nil for connection-level errors).
    public var ref: String?
    public var detail: String?
    /// Suggested delay before retrying, ms.
    public var retryAfterMs: Int?

    private enum CodingKeys: String, CodingKey {
        case relayError, ref, detail, retryAfterMs
    }

    public init(code: String, ref: String? = nil, detail: String? = nil, retryAfterMs: Int? = nil) {
        self.code = code
        self.ref = ref
        self.detail = detail
        self.retryAfterMs = retryAfterMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(String.self, forKey: .relayError)
        ref = try container.decodeIfPresent(String.self, forKey: .ref)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        retryAfterMs = try container.decodeIfPresent(Int.self, forKey: .retryAfterMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .relayError)
        try container.encodeIfPresent(ref, forKey: .ref)
        try container.encodeIfPresent(detail, forKey: .detail)
        try container.encodeIfPresent(retryAfterMs, forKey: .retryAfterMs)
    }

    public var knownCode: Code? { Code(rawValue: code) }
    /// `rate` and `quota` are transient — the sender should retry, not give up.
    public var isRetryable: Bool {
        knownCode == .rate || knownCode == .quota
    }
}

/// `relayFetch` request.
public struct RelayFetchRequest: Codable, Equatable, Sendable {
    /// Max envelopes per page.
    public var limit: Int
    /// Opaque page cursor from `relayFetched` (reserved; nil = first page).
    public var cursor: String?

    public init(limit: Int, cursor: String? = nil) {
        self.limit = limit
        self.cursor = cursor
    }
}

/// `relayPushToken` request.
public struct RelayPushToken: Codable, Equatable, Sendable {
    /// `"alert"` (APNs) or `"voip"` (PushKit).
    public var kind: String
    public var token: String

    public init(kind: String, token: String) {
        self.kind = kind
        self.token = token
    }
}

// MARK: - Codec

extension RelayFrame: Codable {
    private enum Key: String, CodingKey {
        case relayWelcome, relayReceived, relayError, relayNotify, relayFetched
        case relayFetch, relayAck, relayPushToken, relayPing, relayPong
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case let .welcome(welcome):
            try container.encode(welcome, forKey: .relayWelcome)
        case let .received(id):
            try container.encode(id, forKey: .relayReceived)
        case let .error(notice):
            // The error frame is flat at the top level (wire-compatible with
            // the pre-v5 relay) — RelayErrorNotice writes its own keys.
            try notice.encode(to: encoder)
        case let .notify(pending):
            try container.encode(RelayPendingNotice(pending: pending), forKey: .relayNotify)
        case let .fetched(remaining):
            try container.encode(RelayFetchedNotice(remaining: remaining), forKey: .relayFetched)
        case let .fetch(request):
            try container.encode(request, forKey: .relayFetch)
        case let .ack(ids):
            try container.encode(RelayAck(ids: ids), forKey: .relayAck)
        case let .pushToken(token):
            try container.encode(token, forKey: .relayPushToken)
        case .ping:
            try container.encode(1, forKey: .relayPing)
        case .pong:
            try container.encode(1, forKey: .relayPong)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        // Fixed probe order so a (malformed) multi-key frame decodes
        // deterministically.
        if let welcome = try? container.decode(RelayWelcome.self, forKey: .relayWelcome) {
            self = .welcome(welcome)
        } else if let id = try? container.decode(String.self, forKey: .relayReceived) {
            self = .received(id: id)
        } else if container.contains(.relayError) {
            self = .error(try RelayErrorNotice(from: decoder))
        } else if let notice = try? container.decode(RelayPendingNotice.self, forKey: .relayNotify) {
            self = .notify(pending: notice.pending)
        } else if let notice = try? container.decode(RelayFetchedNotice.self, forKey: .relayFetched) {
            self = .fetched(remaining: notice.remaining)
        } else if let request = try? container.decode(RelayFetchRequest.self, forKey: .relayFetch) {
            self = .fetch(request)
        } else if let ack = try? container.decode(RelayAck.self, forKey: .relayAck) {
            self = .ack(ids: ack.ids)
        } else if let token = try? container.decode(RelayPushToken.self, forKey: .relayPushToken) {
            self = .pushToken(token)
        } else if container.contains(.relayPing) {
            self = .ping
        } else if container.contains(.relayPong) {
            self = .pong
        } else {
            throw MeshCoreError.invalidEnvelope("frame carries no relay control key")
        }
    }
}

/// `{"relayNotify": {"pending": n}}`.
public struct RelayPendingNotice: Codable, Equatable, Sendable {
    public var pending: Int
    public init(pending: Int) { self.pending = pending }
}

/// `{"relayFetched": {"remaining": n}}`.
public struct RelayFetchedNotice: Codable, Equatable, Sendable {
    public var remaining: Int
    public init(remaining: Int) { self.remaining = remaining }
}

/// `{"relayAck": {"ids": [...]}}`.
public struct RelayAck: Codable, Equatable, Sendable {
    public var ids: [String]
    public init(ids: [String]) { self.ids = ids }
}

extension RelayFrame {
    /// Encode to one JSON UTF-8 wire message (sorted keys, like envelopes).
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Decode one JSON UTF-8 wire message.
    public static func decode(_ data: Data) throws -> RelayFrame {
        try JSONDecoder().decode(RelayFrame.self, from: data)
    }
}
