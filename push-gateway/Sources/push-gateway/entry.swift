import Vapor

/// Push gateway entry point (PLAN §8): receives content-free "new message"
/// hooks from relays and sends APNs pushes so killed iOS apps wake and pull
/// from their relay.
@main
enum PushGatewayEntryPoint {
    static func main() async throws {
        let env = try Environment.detect()
        let app = try await Application.make(env)
        do {
            try await configure(app)
            try await app.execute()
        } catch {
            app.logger.report(error: error)
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    /// Env-driven bootstrap (GATEWAY_* / APNS_* — see `GatewayConfig`).
    static func configure(_ app: Application) async throws {
        let services = GatewayServices(config: GatewayConfig.fromEnvironment(), logger: app.logger)
        if services.config.sharedSecret == nil {
            services.logger.warning(
                "GATEWAY_SHARED_SECRET is unset: /register and /push accept unauthenticated calls — keep the gateway on an internal network (compose/Caddy)"
            )
        }
        try await configure(app, services: services)
    }

    /// Service-injected bootstrap (tests call this with doubles/configs).
    static func configure(_ app: Application, services: GatewayServices) async throws {
        app.http.server.configuration.hostname = "0.0.0.0" // required inside Docker
        app.http.server.configuration.port = services.config.port
        try routes(app, services: services)
        // Periodic stale-token sweep; interval 0 disables it (tests).
        if services.config.pruneIntervalSeconds > 0 {
            let pruner = StaleTokenPruner(
                tokens: services.tokens,
                intervalSeconds: services.config.pruneIntervalSeconds,
                ttlDays: services.config.tokenTTLDays,
                logger: services.logger
            )
            let task = pruner.start()
            app.lifecycle.use(PrunerShutdown { task.cancel() })
        }
    }
}

/// Cancels the stale-token sweep task when Vapor shuts down.
private struct PrunerShutdown: LifecycleHandler {
    let shutdownHandler: @Sendable () -> Void

    func shutdown(_ application: Application) {
        shutdownHandler()
    }
}
