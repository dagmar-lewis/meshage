import Foundation

/// The five capacity scenarios (PLAN-v5 §5.7 "Capacity: targets, then proof").
enum Scenario: String, CaseIterable {
    case s1 = "S1"
    case s2 = "S2"
    case s3 = "S3"
    case s4 = "S4"
    case s5 = "S5"

    /// One-line description, printed in the run header.
    var summary: String {
        switch self {
        case .s1: return "idle: N authenticated connections, no traffic; drain after disconnect"
        case .s2: return "chat: senders x rate; relayReceived latency, zero non-rate errors"
        case .s3: return "reconnect storm: all clients disconnect and reconnect within a short window"
        case .s4: return "backlog: queue offline, then connect and drain via cursor paging + acks"
        case .s5: return "blobs: concurrent signed PUT /blob/:id + GET"
        }
    }

    /// Scenario defaults (PLAN-v5 §5.7 load column). Every one is overridable
    /// by a flag — the defaults describe the TARGET load, not a laptop run.
    func defaultClients() -> Int {
        switch self {
        case .s1: return 10_000
        case .s2: return 1_000
        case .s3: return 5_000
        case .s4: return 1_000 // senders; one per recipient
        case .s5: return 50
        }
    }

    func defaultDuration() -> Double {
        switch self {
        case .s1: return 30
        case .s2: return 60
        case .s3, .s4: return 0 // bounded by drain, not a hold
        case .s5: return 0 // bounded by uploads per client
        }
    }

    /// Messages per client per minute (S2; plan target 1,000 senders x 10).
    func defaultRate() -> Double {
        switch self {
        case .s2: return 10
        default: return 0
        }
    }

    /// Default blob payload (S5; plan target 10 MiB).
    func defaultBlobBytes() -> Int {
        switch self {
        case .s5: return 10 * 1_048_576
        default: return 0
        }
    }

    /// Budget for the post-reconnect drain (S3 plan: 30 s, S4 plan: 60 s).
    func defaultDrainBudget() -> Double {
        switch self {
        case .s3: return 30
        case .s4: return 60
        default: return 30
        }
    }
}

/// Whether clients send a distinct `X-Forwarded-For` address. The relay trusts
/// XFF from loopback/private peers (`isTrustedProxy`), which is exactly the
/// deployment shape (Caddy/Funnel in front) — one client = one simulated
/// source IP = one per-IP rate bucket, instead of every virtual client sharing
/// the host's single bucket.
enum XFFMode: String {
    case auto
    case on
    case off
}

/// Parsed command line. Flags are hand-rolled (ArgumentParser is not in the
/// package's resolved dependency graph).
struct LoadGenConfig {
    var url = "ws://127.0.0.1:8080/ws"
    var scenario: Scenario?
    var clients: Int?
    var duration: Double?
    var rate: Double?
    var msgBytes = 256
    var blobBytes: Int?
    var concurrency: Int?
    var timeout: Double = 10
    var adminToken: String?
    var ignoreLimits = false
    var json = false
    // Protocol behaviour knobs.
    var fetchLimit = 100
    var persistDelay: Double = 0
    var maxFrameSize = 1_048_576
    var xff: XFFMode = .auto
    // Pass-criteria thresholds (PLAN-v5 §5.7, overridable).
    var connectP95Ms: Double = 5_000
    var receivedP95Ms: Double = 100
    var drainBudget: Double?
    var reconnectWindow: Double = 10
    var drainTimeout: Double = 90
    var blobP95Ms: Double = 30_000
    // Scenario shape knobs.
    var recipients: Int?
    var backlog: Int = 500
    var uploadsPerClient = 2

    /// Derived values that depend on the scenario (defaults per PLAN-v5 §5.7).
    struct Resolved {
        let scenario: Scenario
        let clients: Int
        let duration: Double
        let rate: Double
        let blobBytes: Int
        let concurrency: Int
        let drainBudget: Double
        let recipients: Int
    }

    func resolved() -> Resolved {
        let scenario = scenario ?? .s2
        let clients = self.clients ?? scenario.defaultClients()
        return Resolved(
            scenario: scenario,
            clients: clients,
            duration: duration ?? scenario.defaultDuration(),
            rate: rate ?? scenario.defaultRate(),
            blobBytes: blobBytes ?? scenario.defaultBlobBytes(),
            concurrency: min(concurrency ?? min(clients, 128), clients),
            drainBudget: drainBudget ?? scenario.defaultDrainBudget(),
            recipients: recipients ?? clients
        )
    }

    /// `ws://host:port/ws` split for the WebSocket client and the admin HTTP
    /// base (`http://host:port`) derived from it.
    var httpBase: String {
        guard let components = URLComponents(string: url), let host = components.host else {
            return "http://127.0.0.1:8080"
        }
        return "http://\(host):\(components.port ?? (components.scheme == "wss" ? 443 : 80))"
    }

    // MARK: Parsing

    static func usage() -> String {
        """
        USAGE: swift run loadgen --scenario S1|S2|S3|S4|S5 [flags]

        Flags:
          --url ws://127.0.0.1:8080/ws   relay WebSocket endpoint
          --clients N                    virtual clients (scenario default = PLAN-v5 §5.7 target)
          --duration SECONDS             hold time (S1/S2)
          --rate MSG_PER_CLIENT_PER_MIN  send rate (S2; default 10)
          --msg-bytes N                  routed .msg body size (default 256)
          --blob-bytes N                 S5 blob payload (default 10 MiB)
          --concurrency N                clients connecting/uploading in parallel
          --timeout SECONDS              per-operation deadline (default 10)
          --admin-token TOKEN            enables /admin/stats observation
          --ignore-limits                no send pacing (expect and count `rate` errors)
          --fetch-limit N                relayFetch page size (default 100)
          --persist-delay SECONDS        wait before acking delivered mail (default 0)
          --max-frame-size N             client WebSocket frame cap (default 1 MiB)
          --xff auto|on|off              per-client X-Forwarded-For (default auto)
          --recipients N                 S4 recipient count (default = clients)
          --backlog N                    S4 envelopes per recipient (default 500)
          --uploads-per-client N         S5 PUT+GET rounds per client (default 2)
          --connect-p95-ms N             S1 threshold (default 5000)
          --received-p95-ms N            S2 threshold (default 100, plan §5.7)
          --drain-budget SECONDS         S3/S4 drain threshold (default 30/60)
          --reconnect-window SECONDS     S3 reconnect span (default 10)
          --drain-timeout SECONDS        S1 session-eviction wait (default 90)
          --blob-p95-ms N                S5 latency threshold (default 30000)
          --json                         also print the machine-readable summary
        """
    }

    static func parse(_ arguments: [String]) throws -> LoadGenConfig {
        var config = LoadGenConfig()
        var index = 0
        func value(_ flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw UsageError("missing value for \(flag)")
            }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            let argument = arguments[index]
            let parts = argument.split(separator: "=", maxSplits: 1)
            let flag = String(parts[0])
            func argumentValue() throws -> String {
                if parts.count == 2 { return String(parts[1]) }
                return try value(flag)
            }
            switch flag {
            case "--url": config.url = try argumentValue()
            case "--scenario":
                let raw = try argumentValue()
                guard let scenario = Scenario(rawValue: raw.uppercased()) else {
                    throw UsageError("unknown scenario \(raw) — want S1, S2, S3, S4 or S5\n\n\(usage())")
                }
                config.scenario = scenario
            case "--clients": config.clients = Int(try argumentValue())
            case "--duration": config.duration = Double(try argumentValue())
            case "--rate": config.rate = Double(try argumentValue())
            case "--msg-bytes": config.msgBytes = Int(try argumentValue()) ?? config.msgBytes
            case "--blob-bytes": config.blobBytes = Int(try argumentValue())
            case "--concurrency": config.concurrency = Int(try argumentValue())
            case "--timeout": config.timeout = Double(try argumentValue()) ?? config.timeout
            case "--admin-token": config.adminToken = try argumentValue()
            case "--ignore-limits": config.ignoreLimits = true
            case "--json": config.json = true
            case "--fetch-limit": config.fetchLimit = Int(try argumentValue()) ?? config.fetchLimit
            case "--persist-delay": config.persistDelay = Double(try argumentValue()) ?? config.persistDelay
            case "--max-frame-size": config.maxFrameSize = Int(try argumentValue()) ?? config.maxFrameSize
            case "--xff": config.xff = XFFMode(rawValue: try argumentValue()) ?? .auto
            case "--connect-p95-ms": config.connectP95Ms = Double(try argumentValue()) ?? config.connectP95Ms
            case "--received-p95-ms": config.receivedP95Ms = Double(try argumentValue()) ?? config.receivedP95Ms
            case "--drain-budget": config.drainBudget = Double(try argumentValue())
            case "--reconnect-window": config.reconnectWindow = Double(try argumentValue()) ?? config.reconnectWindow
            case "--drain-timeout": config.drainTimeout = Double(try argumentValue()) ?? config.drainTimeout
            case "--blob-p95-ms": config.blobP95Ms = Double(try argumentValue()) ?? config.blobP95Ms
            case "--recipients": config.recipients = Int(try argumentValue())
            case "--backlog": config.backlog = Int(try argumentValue()) ?? config.backlog
            case "--uploads-per-client": config.uploadsPerClient = Int(try argumentValue()) ?? config.uploadsPerClient
            case "--help", "-h": throw UsageError(usage())
            default: throw UsageError("unknown flag \(flag)\n\n\(usage())")
            }
            index += 1
        }
        guard config.scenario != nil else {
            throw UsageError("--scenario is required\n\n\(usage())")
        }
        return config
    }
}

/// Bad command line: the message is the usage help.
struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
