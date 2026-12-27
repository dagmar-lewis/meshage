import Foundation
import Logging

/// Periodic stale-token sweep (PLAN-v5 §5.5 hardening): drops registrations
/// the app has not re-registered in `GATEWAY_TOKEN_TTL_DAYS` days, so
/// `tokens.json` does not fill with tokens APNs will only reject. Runs as a
/// plain task; cancelled through the Vapor lifecycle on shutdown.
struct StaleTokenPruner: Sendable {
    let tokens: TokenStore
    /// Sleep between sweeps.
    let intervalSeconds: Int
    /// Registrations with `lastSeen` older than this many days are removed.
    let ttlDays: Int
    let logger: Logger

    /// Loop until cancelled: sweep once at boot (cleans up whatever
    /// accumulated while the gateway was down), then after every interval.
    func start() -> Task<Void, Never> {
        Task { await run() }
    }

    func run() async {
        while !Task.isCancelled {
            await pruneOnce()
            do {
                try await Task.sleep(for: .seconds(Int64(intervalSeconds)))
            } catch {
                return // cancelled — gateway shutting down
            }
        }
    }

    /// One sweep pass. Returns the number of identities pruned.
    @discardableResult
    func pruneOnce(at now: Date = Date()) async -> Int {
        let cutoff = now.addingTimeInterval(-Double(ttlDays) * 86_400)
        do {
            let pruned = try await tokens.pruneStale(olderThan: cutoff)
            if pruned > 0 {
                // Count only — no routing IDs in logs.
                logger.info("pruned stale token registrations", metadata: ["count": "\(pruned)"])
            }
            return pruned
        } catch {
            logger.warning("stale-token sweep failed", metadata: ["error": "\(error)"])
            return 0
        }
    }
}
