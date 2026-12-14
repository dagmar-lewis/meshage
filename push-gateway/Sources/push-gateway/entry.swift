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
        try await configure(app, services: services)
    }

    /// Service-injected bootstrap (tests call this with doubles/configs).
    static func configure(_ app: Application, services: GatewayServices) async throws {
        app.http.server.configuration.hostname = "0.0.0.0" // required inside Docker
        app.http.server.configuration.port = services.config.port
        try routes(app, services: services)
    }
}
