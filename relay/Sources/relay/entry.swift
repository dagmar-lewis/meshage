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
    static func configure(_ app: Application) async throws {
        let services = RelayServices(config: RelayConfig.fromEnvironment(), logger: app.logger)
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
