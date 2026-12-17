import Foundation

/// Relay runtime configuration (PLAN §7). Every deployment knob comes from an
/// environment variable so the same Docker image serves the default relay and
/// any self-hosted install.
struct RelayConfig: Sendable {
    // MARK: Environment variables

    /// `RELAY_HOST` — listen address. Must be 0.0.0.0 in Docker (the default),
    /// otherwise the container's port mapping is unreachable.
    var hostname: String = "0.0.0.0"
    /// `RELAY_PORT` — HTTP/WebSocket listen port.
    var port: Int = 8080
    /// `RELAY_DATA_DIR` — root for `inboxes/`, `blobs/` and `registered/`.
    var dataDir: String = "/data"
    /// `RELAY_MAX_INBOX` — queued envelopes per identity before senders get "quota".
    var maxInbox: Int = 500
    /// `RELAY_TTL_DAYS` — retention for inbox envelopes and blobs.
    var ttlDays: Int = 7
    /// `RELAY_MAX_MESSAGE_BYTES` — max WebSocket frame (one JSON envelope) size.
    var maxMessageBytes: Int = 1_048_576
    /// `RELAY_MAX_BLOB_BYTES` — max attachment blob size (PLAN §13: 25 MB).
    var maxBlobBytes: Int = 26_214_400
    /// `RELAY_PUSH_GATEWAY_URL` — base URL of the push gateway (PLAN §8). Unset = no push hook.
    var pushGatewayURL: String?
    /// `RELAY_PUSH_SHARED_SECRET` — sent as `X-Shared-Secret` to the gateway when set.
    var pushSharedSecret: String?
    /// `RELAY_PUSH_REGISTER_SECRET` — forwarded to the gateway's `/register`
    /// when the app binds a push token over the relay socket. Same value as
    /// the gateway's `GATEWAY_SHARED_SECRET` (compose passes it through).
    var pushRegisterSecret: String?
    /// `RELAY_PUBLIC_URL` — public https URL of this relay, advertised in push payloads.
    var publicURL: String?
    /// `RELAY_TURN_SECRET` — enables TURN credentials in `relayWelcome` (PLAN-v5
    /// §6.5): when set, the relay mints time-limited TURN REST credentials
    /// (draft-uberti-behave-turn-rest-00) for the coturn sidecar, which shares
    /// the same secret via `--use-auth-secret`. Unset = no TURN advertised.
    var turnSecret: String?
    /// `RELAY_TURN_TTL_SECONDS` — credential lifetime. Allocations outlive
    /// credential expiry, so 10 minutes comfortably covers call setup.
    var turnTTLSeconds: Int = 600
    /// `RELAY_DAILY_MESSAGE_LIMIT` — per-identity routed-message cap per UTC day (PLAN §12).
    var dailyMessageLimit: Int = 5000
    /// `RELAY_HEARTBEAT_INTERVAL_SECONDS` — server WebSocket ping cadence. A connection
    /// that fails to answer one ping before the next is closed by WebSocketKit itself.
    /// 0 disables. 30 s sits below the ~60 s idle timeouts common in proxies/LBs.
    var heartbeatIntervalSeconds: Int = 30
    /// `RELAY_AUTH_TIMEOUT_SECONDS` — close sockets that never complete the signed-hello
    /// handshake (they previously sat in the session table forever). 0 disables.
    var authTimeoutSeconds: Int = 10
    /// Per-identity message burst (token bucket capacity) for authenticated
    /// traffic. Clients behind one proxy share an IP, so post-auth limits key
    /// on the routing ID; the per-IP bucket remains only as a coarse backstop.
    var identityMessageBurst: Int = 60
    /// Per-identity message refill (tokens per second).
    var identityMessageRefillPerSecond: Double = 20
    /// Per-identity fetch/ack bucket (tokens per minute) — catch-up drains must
    /// not be starved by the message bucket.
    var identityFetchPerMinute: Int = 600
    /// Minimum seconds between push-gateway wake-ups for one recipient —
    /// a burst of queued mail produces one push, not one per envelope.
    var pushCoalesceSeconds: Int = 5
    /// `RELAY_TRUSTED_PROXIES` — IP prefixes (comma-separated) whose
    /// X-Forwarded-For header is trusted. Loopback and RFC1918/private ranges
    /// are always trusted (compose network, Funnel's local proxy); add e.g.
    /// `100.64.` for carrier-grade NAT deployments.
    var trustedProxyPrefixes: [String] = []

    // MARK: Derived abuse-control knobs (code defaults, not env-tunable in v1)

    /// Per-IP token bucket for `POST /register` (tokens per minute).
    var registerBurstPerMinute: Int = 10
    /// Per-IP token bucket for blob GET/PUT (tokens per minute).
    var blobBurstPerMinute: Int = 60
    /// Per-IP token bucket for WebSocket messages, including fetch (tokens per minute).
    var wsMessageBurstPerMinute: Int = 60
    /// Period between TTL sweeps (`CleanupJob`).
    var cleanupInterval: Duration = .seconds(600)

    /// Public URL used in push-hook payloads; falls back to a localhost URL so
    /// local runs still work end-to-end.
    var effectivePublicURL: String { publicURL ?? "http://localhost:\(port)" }

    /// Hostname of `publicURL`, for STUN/TURN URLs in the welcome frame.
    var publicHost: String? {
        guard let publicURL, let components = URLComponents(string: publicURL) else { return nil }
        return components.host
    }

    /// Parse configuration from a process-environment-shaped dictionary.
    /// Unknown/invalid values silently fall back to defaults — the relay must
    /// always boot.
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> RelayConfig {
        var c = RelayConfig()
        c.hostname = env["RELAY_HOST"].nonEmpty ?? c.hostname
        c.port = env.int("RELAY_PORT") ?? c.port
        c.dataDir = env["RELAY_DATA_DIR"].nonEmpty ?? c.dataDir
        c.maxInbox = env.int("RELAY_MAX_INBOX") ?? c.maxInbox
        c.ttlDays = env.int("RELAY_TTL_DAYS") ?? c.ttlDays
        c.maxMessageBytes = env.int("RELAY_MAX_MESSAGE_BYTES") ?? c.maxMessageBytes
        c.maxBlobBytes = env.int("RELAY_MAX_BLOB_BYTES") ?? c.maxBlobBytes
        c.pushGatewayURL = env["RELAY_PUSH_GATEWAY_URL"].nonEmpty
        c.pushSharedSecret = env["RELAY_PUSH_SHARED_SECRET"].nonEmpty
        c.pushRegisterSecret = env["RELAY_PUSH_REGISTER_SECRET"].nonEmpty
        c.publicURL = env["RELAY_PUBLIC_URL"].nonEmpty
        c.turnSecret = env["RELAY_TURN_SECRET"].nonEmpty
        c.turnTTLSeconds = env.int("RELAY_TURN_TTL_SECONDS") ?? c.turnTTLSeconds
        c.dailyMessageLimit = env.int("RELAY_DAILY_MESSAGE_LIMIT") ?? c.dailyMessageLimit
        c.heartbeatIntervalSeconds = env.int("RELAY_HEARTBEAT_INTERVAL_SECONDS") ?? c.heartbeatIntervalSeconds
        c.authTimeoutSeconds = env.int("RELAY_AUTH_TIMEOUT_SECONDS") ?? c.authTimeoutSeconds
        c.identityMessageBurst = env.int("RELAY_IDENTITY_MESSAGE_BURST") ?? c.identityMessageBurst
        c.identityMessageRefillPerSecond = env["RELAY_IDENTITY_MESSAGE_REFILL_PER_SEC"].flatMap { Double($0) }
            ?? c.identityMessageRefillPerSecond
        c.identityFetchPerMinute = env.int("RELAY_IDENTITY_FETCH_PER_MINUTE") ?? c.identityFetchPerMinute
        c.pushCoalesceSeconds = env.int("RELAY_PUSH_COALESCE_SECONDS") ?? c.pushCoalesceSeconds
        if let raw = env["RELAY_TRUSTED_PROXIES"].nonEmpty {
            c.trustedProxyPrefixes = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return c
    }
}

private extension Optional where Wrapped == String {
    /// Nil-safe lookup: present-but-empty env values are treated as unset.
    var nonEmpty: String? {
        flatMap { $0.isEmpty ? nil : $0 }
    }
}

private extension Dictionary where Key == String, Value == String {
    func int(_ key: String) -> Int? {
        self[key].flatMap { Int($0) }
    }
}
