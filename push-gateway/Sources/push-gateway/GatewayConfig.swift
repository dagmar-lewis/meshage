import Foundation

/// Push gateway runtime configuration (PLAN §8). All knobs come from
/// environment variables so the same image serves the default deployment and
/// any self-hosted install.
struct GatewayConfig: Sendable {
    // MARK: Environment variables

    /// `GATEWAY_PORT` — HTTP listen port.
    var port: Int = 8081
    /// `GATEWAY_DATA_DIR` — root for the token registry (`tokens.json`).
    var dataDir: String = "/data"
    /// `APNS_KEY_PATH` — path to the .p8 (PEM) APNs auth key.
    var apnsKeyPath: String?
    /// `APNS_KEY_ID` — 10-char key identifier from the developer portal.
    var apnsKeyID: String?
    /// `APNS_TEAM_ID` — 10-char team identifier.
    var apnsTeamID: String?
    /// `APNS_TOPIC` — app bundle id the pushes are sent to.
    var apnsTopic: String = "app.meshage"
    /// `APNS_ENVIRONMENT` — `sandbox` (api.development.push.apple.com) or
    /// `production` (api.push.apple.com).
    var apnsEnvironment: String = "sandbox"
    /// `GATEWAY_SHARED_SECRET` — when set, /register and /push require the
    /// matching `X-Shared-Secret` header.
    var sharedSecret: String?
    /// `GATEWAY_PUSH_RATE_PER_MIN` — /push token-bucket capacity per calling
    /// IP (burst = the whole minute's budget, refilled continuously).
    var pushRateLimitPerMin: Int = 600
    /// `GATEWAY_REGISTER_RATE_PER_MIN` — same for /register.
    var registerRateLimitPerMin: Int = 120
    /// `GATEWAY_PRUNE_INTERVAL_SECONDS` — how often the stale-token sweep
    /// runs; 0 disables it (tests).
    var pruneIntervalSeconds: Int = 86_400
    /// `GATEWAY_TOKEN_TTL_DAYS` — registrations not re-registered for this
    /// many days are swept from the token registry.
    var tokenTTLDays: Int = 60

    /// APNs credentials are complete when key path, key id and team id are
    /// all set (non-empty). Otherwise the gateway runs with a logging-only
    /// sender so it boots and tests pass without Apple credentials.
    var apnsConfigured: Bool {
        [apnsKeyPath, apnsKeyID, apnsTeamID].allSatisfy { value in
            guard let value, !value.isEmpty else { return false }
            return true
        }
    }

    /// True when `APNS_ENVIRONMENT=production`.
    var apnsIsProduction: Bool {
        apnsEnvironment.lowercased() == "production"
    }

    /// Parse configuration from a process-environment-shaped dictionary.
    /// Unknown/invalid values silently fall back to defaults — the gateway
    /// must always boot.
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> GatewayConfig {
        var c = GatewayConfig()
        c.port = env.int("GATEWAY_PORT") ?? c.port
        c.dataDir = env["GATEWAY_DATA_DIR"].nonEmpty ?? c.dataDir
        c.apnsKeyPath = env["APNS_KEY_PATH"].nonEmpty
        c.apnsKeyID = env["APNS_KEY_ID"].nonEmpty
        c.apnsTeamID = env["APNS_TEAM_ID"].nonEmpty
        c.apnsTopic = env["APNS_TOPIC"].nonEmpty ?? c.apnsTopic
        c.apnsEnvironment = env["APNS_ENVIRONMENT"].nonEmpty ?? c.apnsEnvironment
        c.sharedSecret = env["GATEWAY_SHARED_SECRET"].nonEmpty
        c.pushRateLimitPerMin = max(1, env.int("GATEWAY_PUSH_RATE_PER_MIN") ?? c.pushRateLimitPerMin)
        c.registerRateLimitPerMin = max(1, env.int("GATEWAY_REGISTER_RATE_PER_MIN") ?? c.registerRateLimitPerMin)
        c.pruneIntervalSeconds = max(0, env.int("GATEWAY_PRUNE_INTERVAL_SECONDS") ?? c.pruneIntervalSeconds)
        c.tokenTTLDays = max(1, env.int("GATEWAY_TOKEN_TTL_DAYS") ?? c.tokenTTLDays)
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
