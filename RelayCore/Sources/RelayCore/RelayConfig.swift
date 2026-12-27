import Foundation

/// What the relay does when a recipient's inbox is already at `maxInbox`.
public enum InboxEvictionPolicy: String, Sendable {
    /// Reject the new envelope with a `quota` error (the original behavior).
    /// An attacker who fills an inbox with un-acknowledged mail can then block
    /// newer mail from reaching its owner.
    case rejectNew = "reject-new"
    /// Make room by discarding the oldest queued envelope, so new mail always
    /// lands. Under a flood this trades the oldest unread messages instead.
    case dropOldest = "drop-oldest"
}

/// What the relay does with routed mail from a sender that is not on the
/// recipient's synced allowlist. `normal` stores everything in the main inbox
/// (pre-quarantine behavior); `quarantine` stores unknown-sender mail under
/// the request bucket's smaller caps and TTL.
public enum UnknownSenderPolicy: String, Sendable {
    case normal
    case quarantine
}

/// Relay runtime configuration (PLAN §7). Every deployment knob comes from an
/// environment variable so the same Docker image serves the default relay and
/// any self-hosted install.
public struct RelayConfig: Sendable {
    // MARK: Environment variables

    /// `RELAY_HOST` — listen address. Must be 0.0.0.0 in Docker (the default),
    /// otherwise the container's port mapping is unreachable.
    public var hostname: String = "0.0.0.0"
    /// `RELAY_PORT` — HTTP/WebSocket listen port.
    public var port: Int = 8080
    /// `RELAY_DATA_DIR` — root for `relay.db`, `blobs/` and `relay-identity.json`.
    public var dataDir: String = "/data"
    /// `RELAY_MAX_INBOX` — queued envelopes per identity before the eviction
    /// policy applies (senders get "quota" under `.rejectNew`).
    public var maxInbox: Int = 500
    /// `RELAY_TTL_DAYS` — retention for inbox envelopes and blobs.
    public var ttlDays: Int = 7
    /// `RELAY_CALL_PUSH_FALLBACK_SECONDS` — when a live-delivered `.call`
    /// envelope is still unacked after this long (the write "succeeded" into a
    /// suspended phone's socket that never reads it), send a VoIP push anyway
    /// so the call rings. 0 disables the fallback.
    public var callPushFallbackSeconds: Double = 2.5
    /// `RELAY_CALL_TTL_SECONDS` — how long a `.call` envelope stays deliverable.
    /// A call offer that sat longer than this can only ever be a stale ring.
    public var callTTLSeconds: Int = 120
    /// `RELAY_INBOX_EVICTION` — `reject-new` (default) or `drop-oldest`.
    public var inboxEviction: InboxEvictionPolicy = .rejectNew
    /// `RELAY_MAX_MESSAGE_BYTES` — max WebSocket frame (one JSON envelope) size.
    public var maxMessageBytes: Int = 1_048_576
    /// `RELAY_MAX_BLOB_BYTES` — max attachment blob size (PLAN §13: 25 MB).
    public var maxBlobBytes: Int = 26_214_400
    /// `RELAY_MAX_BLOB_BYTES_PER_IDENTITY` — stored blob bytes one identity may
    /// occupy. Without it a single identity can fill the volume.
    public var maxBlobBytesPerIdentity: Int = 268_435_456
    /// `RELAY_MAX_INBOX_BYTES` — queued envelope bytes per recipient inbox
    /// (count cap `RELAY_MAX_INBOX` alone allows 500 × 1 MiB).
    public var maxInboxBytes: Int64 = 52_428_800
    /// `RELAY_MAX_PER_SENDER_UNACKED` — queued envelopes one sender may hold
    /// in a recipient's inbox; stops one identity occupying all slots.
    public var maxPerSenderUnacked: Int = 100
    /// `RELAY_UNKNOWN_SENDER_POLICY` — `normal` or `quarantine`.
    public var unknownSenderPolicy: UnknownSenderPolicy = .normal
    /// `RELAY_REQUEST_MAX_INBOX` — quarantine/request bucket count cap.
    public var requestMaxInbox: Int = 50
    /// `RELAY_REQUEST_MAX_INBOX_BYTES` — quarantine/request bucket byte cap.
    public var requestMaxInboxBytes: Int64 = 5_242_880
    /// `RELAY_REQUEST_MAX_PER_SENDER` — one unknown sender's request cap.
    public var requestMaxPerSender: Int = 5
    /// `RELAY_REQUEST_TTL_HOURS` — request-bucket retention.
    public var requestTTLHours: Int = 72
    /// `RELAY_STATUS_RETENTION_DAYS` — how long acked/expired/evicted
    /// tombstones answer `relayStatus` queries.
    public var statusRetentionDays: Int = 7
    /// `RELAY_REPORTS_PER_HOUR` — per-identity abuse-report budget.
    public var reportsPerHour: Int = 30
    /// `RELAY_SHED_THRESHOLD_MS` — after a route takes longer than this,
    /// temporarily shed blob uploads and new connections (message routing on
    /// existing sessions is preserved). 0 disables adaptive load shedding.
    public var loadShedThresholdMilliseconds: Double = 2_000
    /// `RELAY_SHED_COOLDOWN_SECONDS` — how long the shed state lasts.
    public var loadShedCooldownSeconds: Int = 10
    /// `RELAY_ADMIN_READ_TOKEN` — optional read-only admin token (stats,
    /// inspections, audit); `RELAY_ADMIN_TOKEN` remains read/write.
    public var adminReadToken: String?
    /// `RELAY_MIN_FREE_BYTES` — refuse to store anything once the data volume
    /// has less free space than this (default 1 GiB).
    public var minFreeBytes: Int64 = 1_073_741_824
    /// `RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS` — delete a blob this long after
    /// its first download (the recipient has persisted it by then). 0 = keep
    /// until the TTL sweep.
    public var blobDeleteAfterFetchSeconds: Int = 3_600
    /// `RELAY_BLOB_ONE_SHOT_GRACE_SECONDS` — for blobs uploaded with the
    /// one-shot flag, delete this soon after first download (still allowing a
    /// slow download to finish); 0 uses `blobDeleteAfterFetchSeconds`.
    public var blobOneShotGraceSeconds: Int = 30
    /// `RELAY_PUSH_GATEWAY_URL` — base URL of the push gateway (PLAN §8). Unset = no push hook.
    public var pushGatewayURL: String?
    /// `RELAY_PUSH_SHARED_SECRET` — sent as `X-Shared-Secret` to the gateway when set.
    public var pushSharedSecret: String?
    /// `RELAY_PUSH_REGISTER_SECRET` — forwarded to the gateway's `/register`
    /// when the app binds a push token over the relay socket. Same value as
    /// the gateway's `GATEWAY_SHARED_SECRET` (compose passes it through).
    public var pushRegisterSecret: String?
    /// `RELAY_PUBLIC_URL` — public https URL of this relay, advertised in push payloads.
    public var publicURL: String?
    /// `RELAY_TURN_SECRET` — enables TURN credentials in `relayWelcome` (PLAN-v5
    /// §6.5): when set, the relay mints time-limited TURN REST credentials
    /// (draft-uberti-behave-turn-rest-00) for the coturn sidecar, which shares
    /// the same secret via `--use-auth-secret`. Unset = no TURN advertised.
    public var turnSecret: String?
    /// `RELAY_TURN_TTL_SECONDS` — credential lifetime. Allocations outlive
    /// credential expiry, so 10 minutes comfortably covers call setup.
    public var turnTTLSeconds: Int = 600
    /// `RELAY_DAILY_MESSAGE_LIMIT` — per-identity routed-message cap per UTC day (PLAN §12).
    public var dailyMessageLimit: Int = 5000
    /// `RELAY_HEARTBEAT_INTERVAL_SECONDS` — server WebSocket ping cadence. A connection
    /// that fails to answer one ping before the next is closed by WebSocketKit itself.
    /// 0 disables. 30 s sits below the ~60 s idle timeouts common in proxies/LBs.
    public var heartbeatIntervalSeconds: Int = 30
    /// `RELAY_AUTH_TIMEOUT_SECONDS` — close sockets that never complete the signed-hello
    /// handshake (they previously sat in the session table forever). 0 disables.
    public var authTimeoutSeconds: Int = 10
    /// `RELAY_POW_DIFFICULTY` — leading zero bits of proof of work required on
    /// the hello (see `ProofOfWork`). Registration is open, so per-identity
    /// limits only bound an attacker who mints identities freely; a small
    /// difficulty makes each identity cost real CPU. ~20 is about a second on
    /// a phone. 0 disables (and keeps unupdated clients working).
    public var powDifficulty: Int = 0
    /// `RELAY_IDENTITY_KEY` — base64 raw P-256 signing private key for the
    /// relay's handshake identity. Unset = generated once and persisted in the
    /// data directory.
    public var identityKey: String?
    /// Per-identity message burst (token bucket capacity) for authenticated
    /// traffic. Clients behind one proxy share an IP, so post-auth limits key
    /// on the routing ID; the per-IP bucket remains only as a coarse backstop.
    public var identityMessageBurst: Int = 60
    /// Per-identity message refill (tokens per second).
    public var identityMessageRefillPerSecond: Double = 20
    /// Per-identity fetch/ack bucket (tokens per minute) — catch-up drains must
    /// not be starved by the message bucket.
    public var identityFetchPerMinute: Int = 600
    /// Per-identity bucket for ephemeral frames (typing), tokens per minute.
    public var ephemeralPerMinute: Int = 120
    /// Minimum seconds between push-gateway wake-ups for one recipient —
    /// a burst of queued mail produces one push, not one per envelope.
    public var pushCoalesceSeconds: Int = 5
    /// `RELAY_TRUSTED_PROXIES` — IP prefixes (comma-separated) whose
    /// X-Forwarded-For header is trusted. Loopback and RFC1918/private ranges
    /// are always trusted (compose network, Funnel's local proxy); add e.g.
    /// `100.64.` for carrier-grade NAT deployments.
    public var trustedProxyPrefixes: [String] = []
    /// `RELAY_ADMIN_TOKEN` — enables `/admin/*` (and `/metrics`, unless
    /// `metricsPublic`) for callers presenting it in `X-Admin-Token`. Unset =
    /// no admin surface at all.
    public var adminToken: String?
    /// `RELAY_METRICS_PUBLIC` — serve `/metrics` without the admin token.
    public var metricsPublic: Bool = false

    // MARK: Per-IP backstop buckets (coarse; per-identity limits are the real ones)

    /// `RELAY_REGISTER_BURST_PER_MINUTE` — per-IP token bucket for `POST /register`.
    public var registerBurstPerMinute: Int = 10
    /// `RELAY_BLOB_BURST_PER_MINUTE` — per-IP token bucket for blob GET/PUT.
    public var blobBurstPerMinute: Int = 60
    /// `RELAY_WS_MESSAGE_BURST_PER_MINUTE` — per-IP token bucket for WebSocket
    /// frames (sends, fetches, acks). PLAN §5.3's backstop is ~6,000/min: many
    /// devices can share one IP (household NAT, carrier CGNAT, a reverse
    /// proxy), so a per-IP cap far below the per-identity limits throttles an
    /// innocent household to a trickle. The per-identity buckets are what
    /// actually bound one client.
    public var wsMessageBurstPerMinute: Int = 6_000
    /// Period between TTL sweeps (`CleanupJob`).
    public var cleanupInterval: Duration = .seconds(600)
    /// Largest accepted `relayEphemeral` payload (one typing envelope).
    public var maxEphemeralBytes: Int = 4_096
    /// Largest accepted `relayBlock` / `relayUnblock` id list.
    public var maxBlockListEntries: Int = 500

    /// Public URL used in push-hook payloads; falls back to a localhost URL so
    /// local runs still work end-to-end.
    public var effectivePublicURL: String { publicURL ?? "http://localhost:\(port)" }

    public init() {}

    /// Hostname of `publicURL`, for STUN/TURN URLs in the welcome frame.
    public var publicHost: String? {
        guard let publicURL, let components = URLComponents(string: publicURL) else { return nil }
        return components.host
    }

    /// Parse configuration from a process-environment-shaped dictionary.
    /// Unknown/invalid values silently fall back to defaults — the relay must
    /// always boot.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> RelayConfig {
        var c = RelayConfig()
        c.hostname = env["RELAY_HOST"].nonEmpty ?? c.hostname
        c.port = env.int("RELAY_PORT") ?? c.port
        c.dataDir = env["RELAY_DATA_DIR"].nonEmpty ?? c.dataDir
        c.maxInbox = env.int("RELAY_MAX_INBOX") ?? c.maxInbox
        c.ttlDays = env.int("RELAY_TTL_DAYS") ?? c.ttlDays
        if let fallback = env["RELAY_CALL_PUSH_FALLBACK_SECONDS"].flatMap({ Double($0) }) {
            c.callPushFallbackSeconds = max(0, fallback)
        }
        c.callTTLSeconds = env.int("RELAY_CALL_TTL_SECONDS") ?? c.callTTLSeconds
        c.inboxEviction = env["RELAY_INBOX_EVICTION"].nonEmpty.flatMap(InboxEvictionPolicy.init(rawValue:)) ?? c.inboxEviction
        c.maxMessageBytes = env.int("RELAY_MAX_MESSAGE_BYTES") ?? c.maxMessageBytes
        c.maxBlobBytes = env.int("RELAY_MAX_BLOB_BYTES") ?? c.maxBlobBytes
        c.maxBlobBytesPerIdentity = env.int("RELAY_MAX_BLOB_BYTES_PER_IDENTITY") ?? c.maxBlobBytesPerIdentity
        if let bytes = env["RELAY_MAX_INBOX_BYTES"].nonEmpty.flatMap({ Int64($0) }) {
            c.maxInboxBytes = max(0, bytes)
        }
        c.maxPerSenderUnacked = env.int("RELAY_MAX_PER_SENDER_UNACKED") ?? c.maxPerSenderUnacked
        c.unknownSenderPolicy = env["RELAY_UNKNOWN_SENDER_POLICY"].nonEmpty.flatMap(UnknownSenderPolicy.init(rawValue:)) ?? c.unknownSenderPolicy
        c.requestMaxInbox = env.int("RELAY_REQUEST_MAX_INBOX") ?? c.requestMaxInbox
        if let bytes = env["RELAY_REQUEST_MAX_INBOX_BYTES"].nonEmpty.flatMap({ Int64($0) }) {
            c.requestMaxInboxBytes = max(0, bytes)
        }
        c.requestMaxPerSender = env.int("RELAY_REQUEST_MAX_PER_SENDER") ?? c.requestMaxPerSender
        c.requestTTLHours = env.int("RELAY_REQUEST_TTL_HOURS") ?? c.requestTTLHours
        c.statusRetentionDays = env.int("RELAY_STATUS_RETENTION_DAYS") ?? c.statusRetentionDays
        c.reportsPerHour = env.int("RELAY_REPORTS_PER_HOUR") ?? c.reportsPerHour
        if let threshold = env["RELAY_SHED_THRESHOLD_MS"].nonEmpty.flatMap({ Double($0) }) {
            c.loadShedThresholdMilliseconds = max(0, threshold)
        }
        c.loadShedCooldownSeconds = env.int("RELAY_SHED_COOLDOWN_SECONDS") ?? c.loadShedCooldownSeconds
        c.adminReadToken = env["RELAY_ADMIN_READ_TOKEN"].nonEmpty
        if let free = env["RELAY_MIN_FREE_BYTES"].nonEmpty.flatMap({ Int64($0) }) {
            c.minFreeBytes = free
        }
        c.blobDeleteAfterFetchSeconds = env.int("RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS") ?? c.blobDeleteAfterFetchSeconds
        c.blobOneShotGraceSeconds = env.int("RELAY_BLOB_ONE_SHOT_GRACE_SECONDS") ?? c.blobOneShotGraceSeconds
        c.pushGatewayURL = env["RELAY_PUSH_GATEWAY_URL"].nonEmpty
        c.pushSharedSecret = env["RELAY_PUSH_SHARED_SECRET"].nonEmpty
        c.pushRegisterSecret = env["RELAY_PUSH_REGISTER_SECRET"].nonEmpty
        c.publicURL = env["RELAY_PUBLIC_URL"].nonEmpty
        c.turnSecret = env["RELAY_TURN_SECRET"].nonEmpty
        c.turnTTLSeconds = env.int("RELAY_TURN_TTL_SECONDS") ?? c.turnTTLSeconds
        c.dailyMessageLimit = env.int("RELAY_DAILY_MESSAGE_LIMIT") ?? c.dailyMessageLimit
        c.heartbeatIntervalSeconds = env.int("RELAY_HEARTBEAT_INTERVAL_SECONDS") ?? c.heartbeatIntervalSeconds
        c.authTimeoutSeconds = env.int("RELAY_AUTH_TIMEOUT_SECONDS") ?? c.authTimeoutSeconds
        c.powDifficulty = env.int("RELAY_POW_DIFFICULTY") ?? c.powDifficulty
        c.identityKey = env["RELAY_IDENTITY_KEY"].nonEmpty
        c.identityMessageBurst = env.int("RELAY_IDENTITY_MESSAGE_BURST") ?? c.identityMessageBurst
        c.identityMessageRefillPerSecond = env["RELAY_IDENTITY_MESSAGE_REFILL_PER_SEC"].flatMap { Double($0) }
            ?? c.identityMessageRefillPerSecond
        c.identityFetchPerMinute = env.int("RELAY_IDENTITY_FETCH_PER_MINUTE") ?? c.identityFetchPerMinute
        c.ephemeralPerMinute = env.int("RELAY_EPHEMERAL_PER_MINUTE") ?? c.ephemeralPerMinute
        c.registerBurstPerMinute = env.int("RELAY_REGISTER_BURST_PER_MINUTE") ?? c.registerBurstPerMinute
        c.blobBurstPerMinute = env.int("RELAY_BLOB_BURST_PER_MINUTE") ?? c.blobBurstPerMinute
        c.wsMessageBurstPerMinute = env.int("RELAY_WS_MESSAGE_BURST_PER_MINUTE") ?? c.wsMessageBurstPerMinute
        c.pushCoalesceSeconds = env.int("RELAY_PUSH_COALESCE_SECONDS") ?? c.pushCoalesceSeconds
        if let raw = env["RELAY_TRUSTED_PROXIES"].nonEmpty {
            c.trustedProxyPrefixes = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        c.adminToken = env["RELAY_ADMIN_TOKEN"].nonEmpty
        c.metricsPublic = env["RELAY_METRICS_PUBLIC"] == "1" || env["RELAY_METRICS_PUBLIC"]?.lowercased() == "true"
        return c
    }
}

extension Optional where Wrapped == String {
    /// Nil-safe lookup: present-but-empty env values are treated as unset.
    var nonEmpty: String? {
        flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension Dictionary where Key == String, Value == String {
    func int(_ key: String) -> Int? {
        self[key].flatMap { Int($0) }
    }
}

/// True when `ip` is an address whose XFF header may be trusted: loopback,
/// RFC1918/private ranges, IPv6 ULA/link-local, or a configured prefix.
public func isTrustedProxy(_ ip: String, _ config: RelayConfig) -> Bool {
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

public enum DiskSpace {
    /// Bytes available to unprivileged users on the volume holding `path`
    /// (`nil` when it cannot be determined).
    public static func available(at path: String) -> Int64? {
        var stats = statfs()
        guard statfs(path, &stats) == 0 else { return nil }
        return Int64(stats.f_bavail) * Int64(stats.f_bsize)
    }
}
