// The load generator entry point (PLAN-v5 §5.7): run ONE scenario against a
// live relay and exit 0 when the plan's pass criteria hold, 1 otherwise.
//
//   swift run loadgen --scenario S2 --url ws://127.0.0.1:8080/ws \
//       --clients 20 --duration 10 --admin-token smoke
//
// Every virtual client carries a real `SoftwareIdentityKeystore` and speaks
// the real hub protocol over a real WebSocket — signatures are the point.

import Foundation
import MeshCore
import NIOCore
import NIOPosix

let config: LoadGenConfig
do {
    let arguments = CommandLine.arguments
    config = try LoadGenConfig.parse(Array(arguments.dropFirst()))
} catch let usage as UsageError {
    FileHandle.standardError.write(Data(usage.description.utf8))
    exit(2)
}

let resolved = config.resolved()
let group = MultiThreadedEventLoopGroup(numberOfThreads: max(2, System.coreCount))
let admin = AdminClient(baseURL: config.httpBase, adminToken: config.adminToken, eventLoopGroup: group)
let stats = RunStats()
let e2e = SendClock()
let wire = WireConfig(
    url: config.url,
    maxFrameSize: config.maxFrameSize,
    fetchLimit: config.fetchLimit,
    persistDelayMs: Int(config.persistDelay * 1_000),
    timeout: .milliseconds(Int64(config.timeout * 1_000)),
    eventLoopGroup: group
)
let context = RunContext(
    config: resolved,
    raw: config,
    wire: wire,
    stats: stats,
    e2e: e2e,
    admin: admin,
    group: group
)

print("== \(resolved.scenario.rawValue) — \(resolved.scenario.summary)")
printTable("run", [
    ("url", config.url),
    ("clients", "\(resolved.clients)"),
    ("duration_s", String(format: "%.1f", resolved.duration)),
    ("rate_per_client_per_min", String(format: "%.1f", resolved.rate)),
    ("msg_bytes", "\(config.msgBytes)"),
    ("concurrency", "\(resolved.concurrency)"),
    ("persist_delay_s", String(format: "%.2f", config.persistDelay)),
    ("fetch_limit", "\(config.fetchLimit)"),
    ("xff", config.xff.rawValue),
    ("ignore_limits", config.ignoreLimits ? "yes (expect rate errors)" : "no"),
])

// The relay must be alive before any client dials it.
let healthy = await admin.waitUntilHealthy(timeout: .seconds(15))
guard healthy else {
    FileHandle.standardError.write(Data("relay at \(config.httpBase) did not answer /health — is it running?\n".utf8))
    exit(2)
}

let adminBefore = await admin.fetchStats()
printAdminStats("admin/stats before", adminBefore)

let started = ContinuousClock.now
let (results, checks): ScenarioResult
switch resolved.scenario {
case .s1: (results, checks) = await runS1(context)
case .s2: (results, checks) = await runS2(context)
case .s3: (results, checks) = await runS3(context)
case .s4: (results, checks) = await runS4(context)
case .s5: (results, checks) = await runS5(context)
}
let wallSeconds = elapsed(since: started)

let adminAfter = await admin.fetchStats()
printAdminStats("admin/stats after (run wall \(String(format: "%.1f", wallSeconds)) s)", adminAfter)

let report = ScenarioReport(
    scenario: resolved.scenario.rawValue,
    pass: checks.allSatisfy { $0.ok },
    parameters: [
        "url": config.url,
        "clients": "\(resolved.clients)",
        "duration_s": String(format: "%.1f", resolved.duration),
        "rate_per_client_per_min": String(format: "%.1f", resolved.rate),
        "msg_bytes": "\(config.msgBytes)",
        "blob_bytes": "\(resolved.blobBytes)",
        "concurrency": "\(resolved.concurrency)",
        "xff": config.xff.rawValue,
        "ignore_limits": config.ignoreLimits ? "true" : "false",
        "wall_s": String(format: "%.1f", wallSeconds),
    ],
    results: Dictionary(uniqueKeysWithValues: results.map { ($0.name, $0.value) }),
    latency: Dictionary(uniqueKeysWithValues: stats.allSeriesNames().map { ($0, stats.summary($0)) }),
    counters: Dictionary(uniqueKeysWithValues: stats.allCounters().map { ($0.name, $0.value) }),
    checks: checks,
    adminBefore: adminBefore,
    adminAfter: adminAfter
)
printReport(report, json: config.json)

try? await admin.shutdown()
try? await group.shutdownGracefully()
fflush(stdout)
exit(report.pass ? 0 : 1)
