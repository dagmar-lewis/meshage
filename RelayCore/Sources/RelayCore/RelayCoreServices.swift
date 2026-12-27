import Foundation
import Logging
import MeshCore

/// Everything the relay needs, wired once. The Vapor server, the cleanup job
/// and tests all build this; tests inject doubles through the memberwise init.
public struct RelayCoreServices: Sendable {
    public let config: RelayConfig
    public let logger: Logger
    public let database: RelayDatabase
    public let inbox: InboxStore
    public let blobs: BlobStore
    public let registrations: RegistrationStore
    public let blocklist: BlocklistStore
    public let pushPrefs: PushPrefsStore
    public let reports: ReportStore
    public let audit: AuditStore
    public let cards: CardStore
    public let quotas: QuotaStore
    public let registerLimiter: RateLimiter
    public let blobLimiter: RateLimiter
    public let wsMessageLimiter: RateLimiter
    public let push: PushNotifying
    public let metrics: RelayMetrics
    /// The relay's initial handshake signing identity (the hub holds the
    /// current one after an admin rotation).
    public let identity: SoftwareIdentityKeystore?
    public let rotationChain: [RelayRotationLink]
    public let hub: WebSocketHub

    /// Production wiring from `config`: one database at `<dataDir>/relay.db`
    /// (importing the pre-SQLite file stores on first start) and the persisted
    /// or configured relay identity.
    public init(config: RelayConfig, logger: Logger, push: PushNotifying) throws {
        try self.init(config: config, logger: logger, push: push, loadIdentity: true)
    }

    /// Open the database named by `config.dataDir` and wire every store to it.
    /// `loadIdentity` false leaves the relay unsigned (tests that inject one).
    public init(config: RelayConfig, logger: Logger, push: PushNotifying, loadIdentity: Bool) throws {
        let dataDir = URL(fileURLWithPath: config.dataDir)
        let database = try RelayDatabase(
            path: dataDir.appendingPathComponent(RelayDatabase.fileName).path,
            legacyDataDir: dataDir
        )
        var identity: SoftwareIdentityKeystore?
        var rotationChain: [RelayRotationLink] = []
        if loadIdentity {
            do {
                let material = try RelayIdentity.loadMaterial(dataDir: dataDir, configuredKey: config.identityKey)
                identity = material.keystore
                rotationChain = material.rotationChain
            } catch {
                logger.error("relay identity unavailable — challenges will be unsigned", metadata: ["error": "\(error)"])
            }
        }
        self.init(
            config: config,
            logger: logger,
            database: database,
            identity: identity,
            push: push,
            rotationChain: rotationChain
        )
    }

    /// Injected wiring (tests pass doubles for any store).
    public init(
        config: RelayConfig,
        logger: Logger,
        database: RelayDatabase,
        identity: SoftwareIdentityKeystore? = nil,
        inbox: InboxStore? = nil,
        blobs: BlobStore? = nil,
        registrations: RegistrationStore? = nil,
        blocklist: BlocklistStore? = nil,
        registerLimiter: RateLimiter? = nil,
        blobLimiter: RateLimiter? = nil,
        wsMessageLimiter: RateLimiter? = nil,
        push: PushNotifying,
        metrics: RelayMetrics = RelayMetrics(),
        rotationChain: [RelayRotationLink] = [],
        pushPrefs: PushPrefsStore? = nil,
        reports: ReportStore? = nil,
        audit: AuditStore? = nil,
        cards: CardStore? = nil,
        quotas: QuotaStore? = nil
    ) {
        let dataDir = URL(fileURLWithPath: config.dataDir)
        let inbox = inbox ?? InboxStore(
            database: database,
            dataDir: dataDir,
            minFreeBytes: config.minFreeBytes,
            defaultTTLDays: config.ttlDays
        )
        let blobs = blobs ?? BlobStore(
            database: database,
            dataDir: dataDir,
            maxBlobBytesPerIdentity: config.maxBlobBytesPerIdentity,
            minFreeBytes: config.minFreeBytes,
            deleteAfterFetchSeconds: config.blobDeleteAfterFetchSeconds,
            oneShotGraceSeconds: config.blobOneShotGraceSeconds
        )
        let registrations = registrations ?? RegistrationStore(database: database)
        let blocklist = blocklist ?? BlocklistStore(database: database)
        let pushPrefs = pushPrefs ?? PushPrefsStore(database: database)
        let reports = reports ?? ReportStore(database: database)
        let audit = audit ?? AuditStore(database: database)
        let cards = cards ?? CardStore(database: database)
        let quotas = quotas ?? QuotaStore(database: database)
        let registerLimiter = registerLimiter ?? RateLimiter(perMinute: config.registerBurstPerMinute)
        let blobLimiter = blobLimiter ?? RateLimiter(perMinute: config.blobBurstPerMinute)
        let wsMessageLimiter = wsMessageLimiter ?? RateLimiter(perMinute: config.wsMessageBurstPerMinute)
        let reportLimiter = RateLimiter(
            capacity: max(1, config.reportsPerHour),
            refillPerSecond: Double(max(1, config.reportsPerHour)) / 3600.0
        )
        self.config = config
        self.logger = logger
        self.database = database
        self.inbox = inbox
        self.blobs = blobs
        self.registrations = registrations
        self.blocklist = blocklist
        self.pushPrefs = pushPrefs
        self.reports = reports
        self.audit = audit
        self.cards = cards
        self.quotas = quotas
        self.registerLimiter = registerLimiter
        self.blobLimiter = blobLimiter
        self.wsMessageLimiter = wsMessageLimiter
        self.push = push
        self.metrics = metrics
        self.identity = identity
        self.rotationChain = rotationChain
        self.hub = WebSocketHub(
            inbox: inbox,
            registrations: registrations,
            blocklist: blocklist,
            limiter: wsMessageLimiter,
            push: push,
            config: config,
            logger: logger,
            metrics: metrics,
            identity: identity,
            rotationChain: rotationChain,
            pushPrefs: pushPrefs,
            reports: reports,
            reportLimiter: reportLimiter,
            quotas: quotas
        )
    }

    /// The whole sweep: expired mail and blobs, counter flush, idle buckets,
    /// status tombstones, expired temporary bans.
    /// Returns what it removed, for the log line.
    @discardableResult
    public func runCleanup(now: Date = Date()) async -> (inbox: Int, blobs: Int, buckets: Int) {
        let cutoff = now.addingTimeInterval(-Double(config.ttlDays) * 86_400)
        let inboxRemoved = await inbox.purge(before: cutoff, at: now)
        let blobsRemoved = await blobs.purge(before: cutoff, at: now)
        let statusRemoved = await inbox.purgeStatus(before: now.addingTimeInterval(-Double(config.statusRetentionDays) * 86_400))
        _ = statusRemoved
        await blocklist.purgeExpiredBans(at: now)
        await registrations.flushCounters(at: now)
        let idle = config.cleanupInterval
        let registerPruned = await registerLimiter.prune(idleLongerThan: idle)
        let blobPruned = await blobLimiter.prune(idleLongerThan: idle)
        let wsPruned = await wsMessageLimiter.prune(idleLongerThan: idle)
        await refreshGauges()
        return (inboxRemoved, blobsRemoved, registerPruned + blobPruned + wsPruned)
    }

    /// Recompute the gauges `/metrics` reports.
    public func refreshGauges() async {
        let depth = await inbox.totalDepth()
        let registrations = await registrations.registeredCount
        let blobBytes = await blobs.totalBytes()
        let connected = await hub.sessionCount()
        let blocks = await blocklist.totalBlockCount()
        let reports = await reports.openCount()
        metrics.setGauge(.inboxDepth, Double(depth))
        metrics.setGauge(.registrations, Double(registrations))
        metrics.setGauge(.blobBytesStored, Double(blobBytes))
        metrics.setGauge(.sessionsConnected, Double(connected))
        metrics.setGauge(.blocks, Double(blocks))
        metrics.setGauge(.reportsPending, Double(reports))
        if let free = DiskSpace.available(at: config.dataDir) {
            metrics.setGauge(.freeBytes, Double(free))
        }
    }

    /// True when the relay can accept traffic: the database takes a write, the
    /// data volume is above its watermark, and the hub is not draining.
    public func isReady() async -> (ready: Bool, reasons: [String]) {
        var reasons: [String] = []
        if !(await database.isWritable()) { reasons.append("database is not writable") }
        if let available = DiskSpace.available(at: config.dataDir), available < config.minFreeBytes {
            reasons.append("data volume is nearly full")
        }
        if await hub.isDraining() { reasons.append("relay is draining") }
        return (reasons.isEmpty, reasons)
    }
}
