import Vapor

/// The ONE relay image (PLAN §7): `@main` entry point. `configure(_:)` is the
/// single bootstrap used by production, Docker and tests.
@main
enum RelayEntryPoint {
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

    /// Env-driven bootstrap: build services from environment variables
    /// (RELAY_* — see `RelayConfig`), wire routes, start the TTL sweep.
    /// `RELAY_LOG_LEVEL` (debug/info/...) turns up handshake/routing logs.
    static func configure(_ app: Application) async throws {
        if let raw = ProcessInfo.processInfo.environment["RELAY_LOG_LEVEL"]?.lowercased(),
           let level = Logger.Level(rawValue: raw) {
            app.logger.logLevel = level
        }
        let services = RelayServices(config: RelayConfig.fromEnvironment(), logger: app.logger)
        // Async routes auto-collect request bodies against this cap BEFORE the
        // handler runs — Vapor's 16 KiB default 413'd every real attachment
        // upload (M5) no matter what the handler did. Raise it to the blob
        // limit (+ slack for envelope overhead).
        app.routes.defaultMaxBodySize = Vapor.ByteCount(value: Int(services.config.maxBlobBytes + 1_024))
        try await configure(app, services: services)
    }

    /// Service-injected bootstrap (tests call this with doubles/configs).
    static func configure(_ app: Application, services: RelayServices) async throws {
        app.http.server.configuration.hostname = services.config.hostname
        app.http.server.configuration.port = services.config.port
        app.storage[RelayServicesKey.self] = services
        try routes(app, services: services)
        app.storage[CleanupTaskKey.self] = CleanupJob.start(
            services: services,
            logger: app.logger,
            interval: services.config.cleanupInterval
        )
        app.lifecycle.use(CleanupLifecycle())
    }
}

/// Access to the service container from Vapor extension points.
struct RelayServicesKey: StorageKey {
    typealias Value = RelayServices
}

extension Application {
    var relayServices: RelayServices? {
        storage[RelayServicesKey.self]
    }
}
