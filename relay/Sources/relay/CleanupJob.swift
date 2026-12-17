import Foundation
import Logging
import Vapor

/// Storage keys + lifecycle wiring for the cleanup task.
struct CleanupTaskKey: StorageKey {
    typealias Value = Task<Void, Never>
}

struct CleanupLifecycle: LifecycleHandler {
    func shutdown(_ application: Application) {
        application.storage[CleanupTaskKey.self]?.cancel()
    }
}

/// Periodic TTL sweep (PLAN §7): expired inbox envelopes, expired blobs,
/// stale rate-limit buckets. Runs on a Task loop started in `configure`,
/// cancelled at shutdown via `CleanupLifecycle`.
enum CleanupJob {
    /// Start the sweep loop. Returns the handle (stored on the app so it can
    /// be cancelled at shutdown).
    static func start(services: RelayServices, logger: Logger, interval: Duration = .seconds(600)) -> Task<Void, Never> {
        Task.detached(priority: .background) {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                await run(services: services, logger: logger)
            }
        }
    }

    /// One sweep pass. Safe to call directly (tests) — it only awaits actors.
    static func run(services: RelayServices, logger: Logger, now: Date = Date()) async {
        let cutoff = now.addingTimeInterval(-Double(services.config.ttlDays) * 86_400)
        let inboxRemoved = await services.inbox.purge(before: cutoff)
        let blobsRemoved = await services.blobs.purge(before: cutoff)
        await services.registrations.flushCounters()
        let idle = services.config.cleanupInterval
        let registerPruned = await services.registerLimiter.prune(idleLongerThan: idle)
        let blobPruned = await services.blobLimiter.prune(idleLongerThan: idle)
        let wsPruned = await services.wsMessageLimiter.prune(idleLongerThan: idle)
        let bucketsPruned = registerPruned + blobPruned + wsPruned
        logger.info(
            "TTL sweep complete",
            metadata: [
                "inboxRemoved": "\(inboxRemoved)",
                "blobsRemoved": "\(blobsRemoved)",
                "rateBucketsPruned": "\(bucketsPruned)",
            ]
        )
    }
}
