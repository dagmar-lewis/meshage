import RelayCore
import Vapor

/// The ONE relay image (PLAN §7): `@main` entry point. `configure(_:)` is the
/// single bootstrap used by production, Docker and tests.
@main
enum RelayEntryPoint {
    static func main() async throws {
        // Docker HEALTHCHECK: ask the running server's /ready and exit with
        // its verdict, so an unhealthy container is restarted by the engine.
        if CommandLine.arguments.contains("--healthcheck") {
            let port = ProcessInfo.processInfo.environment["RELAY_PORT"].flatMap { Int($0) } ?? RelayConfig().port
            let healthy = await probeReady(port: port)
            exit(healthy ? 0 : 1)
        }
        if handleMaintenanceCommand() { return }
        // `--node` is ours (NodeMode), not a Vapor command: strip it before
        // Vapor parses the command line.
        let arguments = CommandLine.arguments.filter { $0 != "--node" }
        let env = try Environment.detect(arguments: arguments)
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

    /// Built-in offline maintenance commands (run before Vapor boots):
    ///   relay --backup <dir>           online-consistent snapshot (safe while serving)
    ///   relay --restore <dir> [--force] restore a verified snapshot into RELAY_DATA_DIR
    ///   relay --verify <dir>           verify checksums + manifest only
    static func handleMaintenanceCommand() -> Bool {
        let args = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
            return args[index + 1]
        }
        let dataDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RELAY_DATA_DIR"] ?? RelayConfig().dataDir)
        do {
            if let backupPath = value(after: "--backup") {
                let target = URL(fileURLWithPath: backupPath)
                try RelayBackup.backup(dataDir: dataDir, to: target)
                print("backup complete: \(target.path) (data: \(dataDir.path))")
                return true
            }
            if let verifyPath = value(after: "--verify") {
                let manifest = try RelayBackup.verify(backupDir: URL(fileURLWithPath: verifyPath))
                print("backup OK: \(manifest.files.count) files, schema v\(manifest.schemaVersion)")
                return true
            }
            if let restorePath = value(after: "--restore") {
                let source = URL(fileURLWithPath: restorePath)
                let force = args.contains("--force")
                let manifest = try RelayBackup.restore(from: source, to: dataDir, force: force)
                print("restore complete: \(manifest.files.count) files -> \(dataDir.path)")
                return true
            }
        } catch {
            FileHandle.standardError.write(Data("relay maintenance command failed: \(error)\n".utf8))
            exit(1)
        }
        return false
    }

    /// GET http://127.0.0.1:<port>/ready with a short timeout.
    static func probeReady(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/ready") else { return false }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 4
        guard let (_, response) = try? await URLSession(configuration: config).data(from: url),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// Env-driven bootstrap: build services from environment variables
    /// (RELAY_* — see `RelayConfig`), wire routes, start the TTL sweep.
    /// `RELAY_LOG_LEVEL` (debug/info/...) turns up handshake/routing logs.
    static func configure(_ app: Application) async throws {
        if let raw = ProcessInfo.processInfo.environment["RELAY_LOG_LEVEL"]?.lowercased(),
           let level = Logger.Level(rawValue: raw) {
            app.logger.logLevel = level
        }
        var config = RelayConfig.fromEnvironment()
        let nodeMode = NodeMode.isEnabled
        if nodeMode {
            NodeMode.applyDefaults(&config)
        }
        let services = try RelayServices(config: config, logger: app.logger)
        if nodeMode {
            NodeMode.printBanner(services: services)
        }
        // The body cap stays at Vapor's small default: every route except the
        // blob upload receives a few hundred bytes, and PUT /blob streams its
        // body itself (see Routes.swift) under RELAY_MAX_BLOB_BYTES. Raising
        // the global cap to the blob limit let any unauthenticated caller make
        // the relay allocate 25 MiB per request on any route.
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
