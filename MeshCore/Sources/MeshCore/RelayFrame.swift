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
    /// Relay → app: end of a fetch page; `remaining` is what is still queued
    /// and `cursor` resumes AFTER this page (nil on relays too old to page).
    case fetched(remaining: Int, cursor: String?)
    /// App → relay: pull queued envelopes (paginated; `cursor` from the last
    /// `fetched` frame, nil = first page).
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
    /// App → relay: stop storing mail from these sender routing IDs for the
    /// authenticated identity. The relay silently accepts-and-drops their
    /// envelopes (the sender still sees `relayReceived`), so a blocked peer
    /// can neither learn it is blocked nor fill the inbox.
    case block(ids: [String])
    /// App → relay: lift a block.
    case unblock(ids: [String])
    /// App → relay: a live-only envelope (typing, presence). `to` is the
    /// recipient bundle (base64) and `data` the signed envelope bytes. The
    /// relay forwards `data` verbatim if the recipient is connected and
    /// otherwise drops it — never stored, never acked, never pushed.
    case ephemeral(to: String, data: Data)
    /// App → relay: ask whether envelopes this identity sent are still queued,
    /// or were acked, expired, or evicted (PLAN-v5 relay status query). The
    /// relay only answers for envelopes whose stored sender equals the
    /// authenticated identity.
    case status(RelayStatusRequest)
    /// Relay → app: per-id status result for `relayStatus`.
    case statusResult([RelayStatusResult])
    /// App → relay: route several signed envelopes in one WebSocket frame.
    /// Each item is processed independently (its own `relayReceived` /
    /// `relayError` frames), saving a round trip per envelope on high-latency
    /// links and outbox drains.
    case batch([Data])
    /// App → relay: publish the senders this identity considers known/trusted
    /// (its contacts) for the unknown-sender request gate.
    case allow(ids: [String])
    /// App → relay: remove senders from the allowlist.
    case unallow(ids: [String])
    /// App → relay: alert-push preferences (mute all alerts or specific
    /// conversations while mail still queues normally). VoIP call pushes are
    /// never suppressed here.
    case pushPrefs(RelayPushPrefs)
    /// App → relay: report an abusive sender (signed by the socket identity,
    /// with message ids and an optional reason) for operator review.
    case report(RelayReportRequest)
    /// Relay → app: a report was recorded under this id.
    case reportAck(id: String)
}

/// Feature strings a relay may advertise in `RelayWelcome.features`.
public enum RelayFeature: Sendable {
    /// A push gateway is wired.
    public static let push = "push"
    /// `iceServers` include TURN.
    public static let turn = "turn"
    /// `relayFetch` honors cursors and `relayFetched` carries one.
    public static let cursor = "cursor"
    /// `relayBlock` / `relayUnblock` are honored.
    public static let block = "block"
    /// `relayEphemeral` is honored.
    public static let ephemeral = "ephemeral"
    /// The push hook forwards sealed previews (`Envelope.push`).
    public static let preview = "preview"
    /// The relay signs its challenge and can be pinned.
    public static let identity = "identity"
    /// `RelayWelcome.limits` is populated.
    public static let limits = "limits"
    /// `relayStatus` / `relayStatusResult` are honored.
    public static let status = "status"
    /// `relayBatch` is honored.
    public static let batch = "batch"
    /// `relayAllow` / `relayUnallow` are honored (unknown-sender gate).
    public static let allow = "allow"
    /// `relayPushPrefs` is honored.
    public static let prefs = "prefs"
    /// `relayReport` is honored.
    public static let report = "report"
    /// Signed contact-card hosting (`/card/:routingID`, `/c/:routingID`).
    public static let cards = "cards"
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
    /// Relay limits advertised to clients so they can pre-check attachment
    /// sizes, expiry, and inbox quotas before hitting an error. Optional so
    /// old relays' welcome frames keep decoding unchanged.
    public var limits: RelayLimits?

    public init(
        heartbeatIntervalMs: Int,
        serverTimeMs: Int64,
        features: [String],
        iceServers: [RelayICEServer]? = nil,
        limits: RelayLimits? = nil
    ) {
        self.heartbeatIntervalMs = heartbeatIntervalMs
        self.serverTimeMs = serverTimeMs
        self.features = features
        self.iceServers = iceServers
        self.limits = limits
    }
}

/// Relay-enforced limits advertised in `RelayWelcome`. All fields are
/// advisory (the relay still enforces them); clients use them to compress or
/// reject oversized uploads and to show accurate retention/expiry.
public struct RelayLimits: Codable, Equatable, Sendable {
    public var maxMessageBytes: Int
    public var maxBlobBytes: Int
    public var maxInbox: Int
    public var maxInboxBytes: Int64
    public var maxPerSenderUnacked: Int
    public var ttlDays: Int
    public var callTTLSeconds: Int
    public var blobDeleteAfterFetchSeconds: Int
    public var powDifficulty: Int

    public init(
        maxMessageBytes: Int,
        maxBlobBytes: Int,
        maxInbox: Int,
        maxInboxBytes: Int64,
        maxPerSenderUnacked: Int,
        ttlDays: Int,
        callTTLSeconds: Int,
        blobDeleteAfterFetchSeconds: Int,
        powDifficulty: Int
    ) {
        self.maxMessageBytes = maxMessageBytes
        self.maxBlobBytes = maxBlobBytes
        self.maxInbox = maxInbox
        self.maxInboxBytes = maxInboxBytes
        self.maxPerSenderUnacked = maxPerSenderUnacked
        self.ttlDays = ttlDays
        self.callTTLSeconds = callTTLSeconds
        self.blobDeleteAfterFetchSeconds = blobDeleteAfterFetchSeconds
        self.powDifficulty = powDifficulty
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
        /// The hello carried no proof of work, or too little (see `ProofOfWork`).
        case pow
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

/// `relayStatus` request: envelope ids whose delivery state the sender asks
/// about. The relay answers only for mail sent by the authenticated identity.
public struct RelayStatusRequest: Codable, Equatable, Sendable {
    public var ids: [String]
    public init(ids: [String]) { self.ids = ids }
}

/// Delivery state of one envelope the sender queued.
public enum RelayDeliveryState: String, Codable, Equatable, Sendable {
    /// Still queued (not acked, not yet expired).
    case queued
    /// The recipient acked it after persisting — the relay deleted the row.
    case acked
    /// Its TTL elapsed before the recipient acked it.
    case expired
    /// Removed to make room (eviction) or purged by a block/delete policy.
    case evicted
    /// No record: never queued through this relay, or beyond tombstone retention.
    case unknown
}

/// One row of `relayStatusResult`.
public struct RelayStatusResult: Codable, Equatable, Sendable {
    public var id: String
    public var state: RelayDeliveryState
    /// Original expiry in ms since epoch, when known (queued/acked/expired).
    public var expiresAtMs: Int64?

    public init(id: String, state: RelayDeliveryState, expiresAtMs: Int64? = nil) {
        self.id = id
        self.state = state
        self.expiresAtMs = expiresAtMs
    }
}

/// `relayPushPrefs` payload: recipient-controlled push policy. Mail still
/// queues and fetches normally; this only suppresses alert pushes. VoIP call
/// pushes are always delivered (a call should ring even in a muted thread).
public struct RelayPushPrefs: Codable, Equatable, Sendable {
    /// Master switch for alert (message) pushes. Default true.
    public var alertPush: Bool
    /// Conversation ids (envelope `conv`) whose alert pushes are suppressed.
    public var mutedConversations: [String]

    public init(alertPush: Bool = true, mutedConversations: [String] = []) {
        self.alertPush = alertPush
        self.mutedConversations = mutedConversations
    }
}

/// `relayReport` payload: an authenticated identity reports an abusive sender.
public struct RelayReportRequest: Codable, Equatable, Sendable {
    /// Routing ID (64 hex) of the reported identity.
    public var accused: String
    /// Envelope ids the reporter received from `accused` (opaque to the relay).
    public var messageIDs: [String]
    /// Optional free-text category/reason.
    public var reason: String?

    public init(accused: String, messageIDs: [String] = [], reason: String? = nil) {
        self.accused = accused
        self.messageIDs = messageIDs
        self.reason = reason
    }
}

// MARK: - Codec

extension RelayFrame: Codable {
    private enum Key: String, CodingKey {
        case relayWelcome, relayReceived, relayError, relayNotify, relayFetched
        case relayFetch, relayAck, relayPushToken, relayPing, relayPong
        case relayBlock, relayUnblock, relayEphemeral
        case relayStatus, relayStatusResult, relayBatch, relayAllow, relayUnallow
        case relayPushPrefs, relayReport, relayReportAck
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
        case let .fetched(remaining, cursor):
            try container.encode(RelayFetchedNotice(remaining: remaining, cursor: cursor), forKey: .relayFetched)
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
        case let .block(ids):
            try container.encode(RelayAck(ids: ids), forKey: .relayBlock)
        case let .unblock(ids):
            try container.encode(RelayAck(ids: ids), forKey: .relayUnblock)
        case let .ephemeral(to, data):
            try container.encode(RelayEphemeralNotice(to: to, data: data), forKey: .relayEphemeral)
        case let .status(request):
            try container.encode(request, forKey: .relayStatus)
        case let .statusResult(results):
            try container.encode(RelayStatusResults(results: results), forKey: .relayStatusResult)
        case let .batch(envelopes):
            try container.encode(RelayBatchRequest(envelopes: envelopes), forKey: .relayBatch)
        case let .allow(ids):
            try container.encode(RelayAck(ids: ids), forKey: .relayAllow)
        case let .unallow(ids):
            try container.encode(RelayAck(ids: ids), forKey: .relayUnallow)
        case let .pushPrefs(prefs):
            try container.encode(prefs, forKey: .relayPushPrefs)
        case let .report(request):
            try container.encode(request, forKey: .relayReport)
        case let .reportAck(id):
            try container.encode(id, forKey: .relayReportAck)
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
            self = .fetched(remaining: notice.remaining, cursor: notice.cursor)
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
        } else if let block = try? container.decode(RelayAck.self, forKey: .relayBlock) {
            self = .block(ids: block.ids)
        } else if let unblock = try? container.decode(RelayAck.self, forKey: .relayUnblock) {
            self = .unblock(ids: unblock.ids)
        } else if let ephemeral = try? container.decode(RelayEphemeralNotice.self, forKey: .relayEphemeral) {
            self = .ephemeral(to: ephemeral.to, data: ephemeral.data)
        } else if let request = try? container.decode(RelayStatusRequest.self, forKey: .relayStatus) {
            self = .status(request)
        } else if let results = try? container.decode(RelayStatusResults.self, forKey: .relayStatusResult) {
            self = .statusResult(results.results)
        } else if let batch = try? container.decode(RelayBatchRequest.self, forKey: .relayBatch) {
            self = .batch(batch.envelopes)
        } else if let allow = try? container.decode(RelayAck.self, forKey: .relayAllow) {
            self = .allow(ids: allow.ids)
        } else if let unallow = try? container.decode(RelayAck.self, forKey: .relayUnallow) {
            self = .unallow(ids: unallow.ids)
        } else if let prefs = try? container.decode(RelayPushPrefs.self, forKey: .relayPushPrefs) {
            self = .pushPrefs(prefs)
        } else if let report = try? container.decode(RelayReportRequest.self, forKey: .relayReport) {
            self = .report(report)
        } else if let id = try? container.decode(String.self, forKey: .relayReportAck) {
            self = .reportAck(id: id)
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

/// `{"relayFetched": {"remaining": n, "cursor": "…"}}`. `cursor` is opaque;
/// pass it back in the next `relayFetch` to get the following page.
public struct RelayFetchedNotice: Codable, Equatable, Sendable {
    public var remaining: Int
    public var cursor: String?
    public init(remaining: Int, cursor: String? = nil) {
        self.remaining = remaining
        self.cursor = cursor
    }
}

/// `{"relayAck": {"ids": [...]}}` / `{"relayBlock": …}` / `{"relayUnblock": …}`.
public struct RelayAck: Codable, Equatable, Sendable {
    public var ids: [String]
    public init(ids: [String]) { self.ids = ids }
}

/// Wire wrapper for `relayStatusResult`.
public struct RelayStatusResults: Codable, Equatable, Sendable {
    public var results: [RelayStatusResult]
    public init(results: [RelayStatusResult]) { self.results = results }
}

/// Wire wrapper for `relayBatch`: each entry is the UTF-8 JSON bytes of one
/// signed envelope (base64 on the wire, like `relayEphemeral.data`).
public struct RelayBatchRequest: Codable, Equatable, Sendable {
    public var envelopes: [Data]
    public init(envelopes: [Data]) { self.envelopes = envelopes }
}

/// `{"relayEphemeral": {"to": "<bundle b64>", "data": "<envelope b64>"}}`.
public struct RelayEphemeralNotice: Codable, Equatable, Sendable {
    public var to: String
    public var data: Data
    public init(to: String, data: Data) {
        self.to = to
        self.data = data
    }
}

extension RelayFrame {
    /// `fetched` without a resume cursor (relays too old to page).
    public static func fetched(remaining: Int) -> RelayFrame {
        .fetched(remaining: remaining, cursor: nil)
    }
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
