import Foundation
import Logging
import MeshCore
import NIOCore
import RelayCore
import Vapor

/// Service container shared by routes and the cleanup job: the Vapor layer's
/// view of `RelayCoreServices`, with the same property names the routes and
/// tests have always used.
public struct RelayServices: Sendable {
    public let core: RelayCoreServices
    /// In-memory nonce/replay cache for the signed HTTP fallback API.
    public let httpNonces = HTTPNonceStore()

    public var config: RelayConfig { core.config }
    public var logger: Logger { core.logger }
    public var inbox: InboxStore { core.inbox }
    public var blobs: BlobStore { core.blobs }
    public var registrations: RegistrationStore { core.registrations }
    public var blocklist: BlocklistStore { core.blocklist }
    public var pushPrefs: PushPrefsStore { core.pushPrefs }
    public var reports: ReportStore { core.reports }
    public var audit: AuditStore { core.audit }
    public var cards: CardStore { core.cards }
    public var quotas: QuotaStore { core.quotas }
    public var registerLimiter: RateLimiter { core.registerLimiter }
    public var blobLimiter: RateLimiter { core.blobLimiter }
    public var wsMessageLimiter: RateLimiter { core.wsMessageLimiter }
    public var push: PushNotifying { core.push }
    public var metrics: RelayMetrics { core.metrics }
    public var identity: SoftwareIdentityKeystore? { core.identity }
    public var hub: WebSocketHub { core.hub }

    /// Wire every service from `config`. The push hook defaults to the HTTP
    /// gateway described by `RELAY_PUSH_GATEWAY_URL` (a no-op when unset).
    public init(
        config: RelayConfig,
        logger: Logger,
        inbox: InboxStore? = nil,
        blobs: BlobStore? = nil,
        registrations: RegistrationStore? = nil,
        registerLimiter: RateLimiter? = nil,
        blobLimiter: RateLimiter? = nil,
        wsMessageLimiter: RateLimiter? = nil,
        push: PushNotifying? = nil,
        metrics: RelayMetrics? = nil
    ) throws {
        let metrics = metrics ?? RelayMetrics()
        let resolvedPush = push ?? RelayPushHook.make(config: config, logger: logger, metrics: metrics)
        let dataDir = URL(fileURLWithPath: config.dataDir)
        let database = try RelayDatabase(
            path: dataDir.appendingPathComponent(RelayDatabase.fileName).path,
            legacyDataDir: dataDir
        )
        let material = try? RelayIdentity.loadMaterial(dataDir: dataDir, configuredKey: config.identityKey)
        core = RelayCoreServices(
            config: config,
            logger: logger,
            database: database,
            identity: material?.keystore,
            inbox: inbox,
            blobs: blobs,
            registrations: registrations,
            registerLimiter: registerLimiter,
            blobLimiter: blobLimiter,
            wsMessageLimiter: wsMessageLimiter,
            push: resolvedPush,
            metrics: metrics,
            rotationChain: material?.rotationChain ?? []
        )
    }
}

/// HTTP surface (PLAN §7): health, readiness, metrics, admin, signed
/// registration, blob store, contact-card hosting, WebSocket. All handlers are
/// written against `RelayServices` so they are identical in production/tests.
func routes(_ app: Application, services: RelayServices) throws {
    let processStart = Date()

    // MARK: Health

    app.get("health") { _ in
        HealthResponse(ok: true, version: 1)
    }

    // Readiness: the database takes a write, the volume is above its
    // watermark, and the relay is not in maintenance drain.
    app.get("ready") { req async throws -> Response in
        let (ready, reasons) = await services.core.isReady()
        let body = ReadinessResponse(ready: ready, reasons: reasons)
        return try json(body, status: ready ? .ok : .serviceUnavailable)
    }

    // MARK: Metrics and admin (RELAY_ADMIN_TOKEN / RELAY_ADMIN_READ_TOKEN)

    app.get("metrics") { req async throws -> Response in
        guard services.config.metricsPublic || authorize(req, services, role: .read) else {
            throw Abort(.unauthorized, reason: "set X-Admin-Token to RELAY_ADMIN_TOKEN")
        }
        await services.core.refreshGauges()
        return Response(status: .ok, headers: ["Content-Type": "text/plain; version=0.0.4; charset=utf-8"], body: .init(data: Data(services.metrics.render().utf8)))
    }

    let readAdmin = app.grouped(AdminGuard(services: services, role: .read))
    let admin = app.grouped(AdminGuard(services: services, role: .write))

    readAdmin.get("admin", "stats") { req async throws -> Response in
        let depths = await services.inbox.depths(limit: 50)
        let bans = await services.blocklist.banned()
        let sessions = await services.hub.sessionCount()
        let connected = await services.hub.connectedRoutingIDs()
        let registrations = await services.registrations.registeredCount
        let blobBytes = await services.blobs.totalBytes()
        let inboxBytes = await services.inbox.storedBytes()
        let runtime = await services.hub.runtimeSnapshot()
        let signing = await services.hub.signingAvailable()
        let blocks = await services.blocklist.totalBlockCount()
        let reportsOpen = await services.reports.openCount()
        let stats = AdminStats(
            uptimeSeconds: Int(Date().timeIntervalSince(processStart)),
            sessions: sessions,
            connectedIdentities: connected.count,
            registrations: registrations,
            inboxDepth: depths.map { AdminInboxDepth(routingID: $0.routingID, count: $0.count) },
            inboxBytes: inboxBytes,
            blobBytes: blobBytes,
            freeBytes: DiskSpace.available(at: services.config.dataDir),
            bans: bans.map { AdminBan(routingID: $0.routingID, reason: $0.reason, createdAt: $0.createdAt, expiresAt: $0.expiresAt) },
            signedChallenge: signing,
            powDifficulty: runtime.powDifficulty,
            metrics: services.metrics.snapshot(),
            draining: runtime.draining,
            blocks: blocks,
            reportsOpen: reportsOpen
        )
        return try json(stats)
    }

    readAdmin.get("admin", "bans") { _ async throws -> Response in
        let bans = await services.blocklist.banned()
        return try json(bans.map { AdminBan(routingID: $0.routingID, reason: $0.reason, createdAt: $0.createdAt, expiresAt: $0.expiresAt) })
    }

    readAdmin.get("admin", "shadow-bans") { _ async throws -> Response in
        let bans = await services.blocklist.shadowBanned()
        return try json(bans.map { AdminBan(routingID: $0.routingID, reason: $0.reason, createdAt: $0.createdAt, expiresAt: nil) })
    }

    readAdmin.get("admin", "reports") { req async throws -> Response in
        let status = req.query[String.self, at: "status"]
        let limit = req.query[Int.self, at: "limit"] ?? 100
        let list = try await services.reports.list(status: status, limit: limit)
        return try json(list)
    }

    readAdmin.get("admin", "audit") { req async throws -> Response in
        let limit = req.query[Int.self, at: "limit"] ?? 100
        return try json(await services.audit.list(limit: limit))
    }

    readAdmin.get("admin", "config") { _ async throws -> Response in
        let runtime = await services.hub.runtimeSnapshot()
        let response = AdminConfigResponse(
            relayURL: services.config.effectivePublicURL,
            limits: RelayLimits(
                maxMessageBytes: services.config.maxMessageBytes,
                maxBlobBytes: services.config.maxBlobBytes,
                maxInbox: services.config.maxInbox,
                maxInboxBytes: services.config.maxInboxBytes,
                maxPerSenderUnacked: services.config.maxPerSenderUnacked,
                ttlDays: services.config.ttlDays,
                callTTLSeconds: services.config.callTTLSeconds,
                blobDeleteAfterFetchSeconds: services.config.blobDeleteAfterFetchSeconds,
                powDifficulty: runtime.powDifficulty
            ),
            unknownSenderPolicy: services.config.unknownSenderPolicy.rawValue,
            requestMaxInbox: services.config.requestMaxInbox,
            requestMaxPerSender: services.config.requestMaxPerSender,
            requestTTLHours: services.config.requestTTLHours,
            pushGatewayConfigured: services.config.pushGatewayURL?.isEmpty == false,
            turnConfigured: services.config.turnSecret?.isEmpty == false,
            adminTokenConfigured: services.config.adminToken?.isEmpty == false,
            adminReadTokenConfigured: services.config.adminReadToken?.isEmpty == false,
            metricsPublic: services.config.metricsPublic,
            draining: runtime.draining,
            inboxEviction: runtime.inboxEviction.rawValue,
            schemaVersion: RelayDatabase.schemaVersion
        )
        return try json(response)
    }

    readAdmin.get("admin", "inbox", ":routingID") { req async throws -> Response in
        let routingID = req.parameters.get("routingID") ?? ""
        guard RoutingID.isValid(routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        guard let summary = await services.inbox.adminSummary(routingID: routingID) else {
            throw Abort(.internalServerError, reason: "could not inspect inbox")
        }
        return try json(summary)
    }

    readAdmin.get("admin", "sessions") { _ async throws -> Response in
        let ids = await services.hub.connectedRoutingIDs()
        return try json(AdminSessionsResponse(sessions: ids, count: ids.count))
    }

    readAdmin.get("admin", "settings") { _ async throws -> Response in
        let runtime = await services.hub.runtimeSnapshot()
        return try json(AdminSettingsResponse(
            powDifficulty: runtime.powDifficulty,
            inboxEviction: runtime.inboxEviction.rawValue,
            draining: runtime.draining
        ))
    }

    admin.post("admin", "ban") { req async throws -> Response in
        let body = try req.content.decode(AdminBanRequest.self)
        guard RoutingID.isValid(body.routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        var expiresAt: Date?
        if let duration = body.durationSeconds {
            guard duration.isFinite, duration > 0 else {
                throw Abort(.badRequest, reason: "durationSeconds must be a positive number")
            }
            expiresAt = Date().addingTimeInterval(min(duration, 10 * 365 * 86_400))
        }
        await services.blocklist.ban(body.routingID, reason: body.reason ?? "", until: expiresAt)
        let closed = await services.hub.disconnect(routingID: body.routingID)
        await services.audit.record(action: "ban", target: body.routingID, detail: body.reason ?? "", actor: "admin")
        services.logger.notice("operator banned an identity", metadata: [
            "routingID": .string(RoutingID.logPrefix(body.routingID)),
            "closedSessions": .string("\(closed)"),
        ])
        return try json(AdminBanResult(routingID: body.routingID, banned: true, closedSessions: closed, expiresAt: expiresAt), status: .ok)
    }

    admin.post("admin", "unban") { req async throws -> Response in
        let body = try req.content.decode(AdminBanRequest.self)
        guard RoutingID.isValid(body.routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        let unbanned = await services.blocklist.unban(body.routingID)
        if unbanned { await services.audit.record(action: "unban", target: body.routingID, actor: "admin") }
        return try json(AdminBanResult(routingID: body.routingID, banned: false, closedSessions: 0, expiresAt: nil), status: unbanned ? .ok : .notFound)
    }

    admin.post("admin", "shadow-ban") { req async throws -> Response in
        let body = try req.content.decode(AdminBanRequest.self)
        guard RoutingID.isValid(body.routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        await services.blocklist.shadowBan(body.routingID, reason: body.reason ?? "")
        await services.audit.record(action: "shadow-ban", target: body.routingID, detail: body.reason ?? "", actor: "admin")
        return try json(AdminShadowBanResult(routingID: body.routingID, shadowBanned: true), status: .ok)
    }

    admin.post("admin", "shadow-unban") { req async throws -> Response in
        let body = try req.content.decode(AdminBanRequest.self)
        guard RoutingID.isValid(body.routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        let removed = await services.blocklist.shadowUnban(body.routingID)
        if removed { await services.audit.record(action: "shadow-unban", target: body.routingID, actor: "admin") }
        return try json(AdminShadowBanResult(routingID: body.routingID, shadowBanned: false), status: removed ? .ok : .notFound)
    }

    admin.post("admin", "reports", ":id", "resolve") { req async throws -> Response in
        let id = req.parameters.get("id") ?? ""
        struct ResolveBody: Decodable { let status: String? }
        let body = (try? req.content.decode(ResolveBody.self)) ?? ResolveBody(status: nil)
        let raw = body.status ?? ReportStatus.resolved.rawValue
        guard let status = ReportStatus(rawValue: raw), status != .open else {
            throw Abort(.badRequest, reason: "status must be resolved or dismissed")
        }
        let resolved = try await services.reports.resolve(id: id, status: status)
        guard resolved else { throw Abort(.notFound, reason: "report not found") }
        await services.audit.record(action: "report-\(status.rawValue)", target: id, actor: "admin")
        services.metrics.increment(.reportsResolved)
        return try json(AdminReportResolveResult(id: id, status: status.rawValue))
    }

    admin.post("admin", "prune") { _ async throws -> Response in
        let result = await services.core.runCleanup()
        await services.audit.record(action: "prune", detail: "inbox=\(result.inbox) blobs=\(result.blobs)", actor: "admin")
        return try json(PruneResult(inbox: result.inbox, blobs: result.blobs, rateBuckets: result.buckets), status: .ok)
    }

    admin.delete("admin", "registrations", ":routingID") { req async throws -> Response in
        let routingID = req.parameters.get("routingID") ?? ""
        guard RoutingID.isValid(routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        let forgotten = await services.registrations.forget(routingID)
        if forgotten { await services.audit.record(action: "registration-delete", target: routingID, actor: "admin") }
        return Response(status: forgotten ? .noContent : .notFound)
    }

    readAdmin.get("admin", "quotas") { _ async throws -> Response in
        return try json(await services.quotas.all())
    }

    admin.put("admin", "quotas", ":routingID") { req async throws -> Response in
        let routingID = req.parameters.get("routingID") ?? ""
        guard RoutingID.isValid(routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        let body = try req.content.decode(QuotaOverrideRequest.self)
        if let value = body.maxInbox, value < 0 { throw Abort(.badRequest, reason: "maxInbox must be >= 0") }
        if let value = body.maxInboxBytes, value < 0 { throw Abort(.badRequest, reason: "maxInboxBytes must be >= 0") }
        if let value = body.maxPerSenderUnacked, value < 0 { throw Abort(.badRequest, reason: "maxPerSenderUnacked must be >= 0") }
        if let value = body.dailyMessageLimit, value < 0 { throw Abort(.badRequest, reason: "dailyMessageLimit must be >= 0") }
        let record = QuotaOverrideRecord(
            routingID: routingID,
            maxInbox: body.maxInbox,
            maxInboxBytes: body.maxInboxBytes,
            maxPerSenderUnacked: body.maxPerSenderUnacked,
            dailyMessageLimit: body.dailyMessageLimit
        )
        try await services.quotas.put(record)
        await services.audit.record(action: "quota-set", target: routingID, actor: "admin")
        let stored = await services.quotas.override(for: routingID) ?? record
        return try json(stored)
    }

    admin.delete("admin", "quotas", ":routingID") { req async throws -> Response in
        let routingID = req.parameters.get("routingID") ?? ""
        guard RoutingID.isValid(routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        let removed = try await services.quotas.delete(routingID: routingID)
        if removed { await services.audit.record(action: "quota-delete", target: routingID, actor: "admin") }
        return Response(status: removed ? .noContent : .notFound)
    }

    admin.post("admin", "drain") { _ async throws -> Response in
        let closed = await services.hub.setDraining(true)
        await services.audit.record(action: "drain", detail: "closed=\(closed)", actor: "admin")
        return try json(AdminDrainResult(draining: true, closedSessions: closed))
    }

    admin.post("admin", "resume") { _ async throws -> Response in
        _ = await services.hub.setDraining(false)
        await services.audit.record(action: "resume", actor: "admin")
        return try json(AdminDrainResult(draining: false, closedSessions: 0))
    }

    admin.post("admin", "settings") { req async throws -> Response in
        let body = try req.content.decode(AdminSettingsRequest.self)
        var eviction: InboxEvictionPolicy?
        if let raw = body.inboxEviction {
            guard let parsed = InboxEvictionPolicy(rawValue: raw) else {
                throw Abort(.badRequest, reason: "inboxEviction must be reject-new or drop-oldest")
            }
            eviction = parsed
        }
        if let pow = body.powDifficulty, !(0...32).contains(pow) {
            throw Abort(.badRequest, reason: "powDifficulty must be 0...32")
        }
        await services.hub.setRuntimeSettings(powDifficulty: body.powDifficulty, inboxEviction: eviction)
        await services.audit.record(action: "settings", detail: "pow=\(body.powDifficulty.map(String.init) ?? "-") eviction=\(body.inboxEviction ?? "-")", actor: "admin")
        let runtime = await services.hub.runtimeSnapshot()
        return try json(AdminSettingsResponse(
            powDifficulty: runtime.powDifficulty,
            inboxEviction: runtime.inboxEviction.rawValue,
            draining: runtime.draining
        ))
    }

    admin.post("admin", "rotate-identity") { _ async throws -> Response in
        guard services.config.identityKey == nil else {
            throw Abort(.conflict, reason: "identity is configured via RELAY_IDENTITY_KEY and cannot be rotated in place")
        }
        let dataDir = URL(fileURLWithPath: services.config.dataDir)
        let material: RelayIdentityMaterial
        do {
            material = try RelayIdentity.rotate(dataDir: dataDir)
        } catch {
            throw Abort(.internalServerError, reason: "identity rotation failed: \(error)")
        }
        await services.hub.updateRelayIdentity(signer: material.keystore, rotationChain: material.rotationChain)
        services.metrics.increment(.identityRotations)
        let routingID = Fingerprint.routingID(for: material.keystore.publicBundle)
        await services.audit.record(action: "rotate-identity", target: routingID, detail: "chain=\(material.rotationChain.count)", actor: "admin")
        return try json(AdminRotateResult(
            sender: material.keystore.publicBundle.base64,
            routingID: routingID,
            chainLength: material.rotationChain.count
        ))
    }

    // MARK: Registration (PLAN §7: signed registration by identity key)

    app.post("register") { req async throws -> RegisterResponse in
        guard await services.registerLimiter.allow(clientIP(req, config: services.config)) else {
            throw Abort(.tooManyRequests, reason: "registration rate limited")
        }
        let body: RegisterRequestBody
        do {
            body = try req.content.decode(RegisterRequestBody.self)
        } catch {
            throw Abort(.badRequest, reason: "malformed registration payload")
        }
        guard let bundle = IdentityPublicBundle(base64: body.pub),
              let sig = Data(base64Encoded: body.sig),
              !Fingerprint.routingID(for: bundle).isEmpty else {
            throw Abort(.badRequest, reason: "identity bundle malformed")
        }
        let routingID = Fingerprint.routingID(for: bundle)
        // Check the ban BEFORE writing anything: a banned identity must not
        // refresh its registration record or counters.
        if await services.blocklist.isBanned(routingID) {
            throw Abort(.forbidden, reason: "this identity is banned")
        }
        guard bundle.verify(signature: sig, over: Data("register".utf8)) else {
            throw Abort(.badRequest, reason: "signature invalid")
        }
        do {
            _ = try await services.registrations.register(bundle)
        } catch {
            throw Abort(.internalServerError, reason: "registration could not be persisted")
        }
        return RegisterResponse(ok: true, routingID: routingID)
    }

    // MARK: Blobs (opaque encrypted attachments; signed/content-bound uploads)

    // GET requires a signed identity and is restricted to the announced
    // recipient (or uploader) once the blob carries a recipient binding.
    app.get("blob", ":id") { req async throws -> Response in
        let id = req.parameters.get("id") ?? ""
        guard BlobStore.isValidID(id) else {
            throw Abort(.badRequest, reason: "blob id must be a canonical UUID")
        }
        let requesterID = try blobAccessIdentity(req, action: "GET", id: id, services: services)
        guard !(await services.blocklist.isBanned(requesterID)) else {
            throw Abort(.forbidden, reason: "this identity is banned")
        }
        guard await services.blobLimiter.allow(clientIP(req, config: services.config)) else {
            throw Abort(.tooManyRequests, reason: "blob rate limited")
        }
        guard let record = await services.blobs.record(id: id) else {
            throw Abort(.notFound, reason: "blob absent or expired")
        }
        if let recipient = record.recipient, requesterID != recipient, requesterID != record.owner {
            throw Abort(.forbidden, reason: "this blob belongs to another recipient")
        }
        do {
            let url = try await services.blobs.locate(id: id, ttlDays: services.config.ttlDays)
            services.metrics.increment(.blobDownloads)
            let response = try await req.fileio.asyncStreamFile(
                at: url.path,
                mediaType: HTTPMediaType(type: "application", subType: "octet-stream")
            )
            return response
        } catch BlobError.invalidID {
            throw Abort(.badRequest, reason: "blob id must be a canonical UUID")
        } catch BlobError.notFound {
            throw Abort(.notFound, reason: "blob absent or expired")
        }
    }

    // Resumable upload status: how many bytes the relay has staged for `id`.
    app.get("blob", ":id", "upload") { req async throws -> Response in
        let id = req.parameters.get("id") ?? ""
        guard BlobStore.isValidID(id) else {
            throw Abort(.badRequest, reason: "blob id must be a canonical UUID")
        }
        let requesterID = try blobAccessIdentity(req, action: "UPLOAD-STATUS", id: id, services: services)
        guard !(await services.blocklist.isBanned(requesterID)) else {
            throw Abort(.forbidden, reason: "this identity is banned")
        }
        let offset = await services.blobs.uploadOffset(id: id)
        return try json(UploadStatusResponse(offset: offset))
    }

    app.post("blob", ":id", "ack") { req async throws -> Response in
        let id = req.parameters.get("id") ?? ""
        guard BlobStore.isValidID(id) else {
            throw Abort(.badRequest, reason: "blob id must be a canonical UUID")
        }
        let requesterID = try blobAccessIdentity(req, action: "ACK", id: id, services: services)
        guard !(await services.blocklist.isBanned(requesterID)) else {
            throw Abort(.forbidden, reason: "this identity is banned")
        }
        guard let record = await services.blobs.record(id: id) else {
            throw Abort(.notFound, reason: "blob absent or expired")
        }
        if let recipient = record.recipient, requesterID != recipient, requesterID != record.owner {
            throw Abort(.forbidden, reason: "this blob belongs to another recipient")
        }
        _ = await services.blobs.delete(id: id)
        return Response(status: .noContent)
    }

    // PUT streams the request body to a staged file while hashing it; the
    // signature binds id + recipient + ciphertext SHA-256 + TTL + one-shot, so
    // captured headers cannot overwrite a blob with different bytes.
    app.on(.PUT, "blob", ":id", body: .stream) { req -> EventLoopFuture<Response> in
        let id = req.parameters.get("id") ?? ""
        guard BlobStore.isValidID(id) else {
            return req.eventLoop.future(error: Abort(.badRequest, reason: "blob id must be a canonical UUID"))
        }
        let auth: BlobPutAuth
        do {
            auth = try parseBlobPutAuth(req, id: id, config: services.config)
        } catch {
            return req.eventLoop.future(error: error)
        }
        let loop = req.eventLoop
        let promise = loop.makePromise(of: Response.self)
        let fileIO = req.application.fileio
        let maxBytes = services.config.maxBlobBytes
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshage-blob-upload-\(UUID().uuidString)")

        Task {
            var handle: NIOFileHandle?
            let hash = StreamingSHA256()
            do {
                guard await services.blobLimiter.allow(clientIP(req, config: services.config)) else {
                    throw Abort(.tooManyRequests, reason: "blob rate limited")
                }
                if await services.hub.shouldShed() {
                    services.metrics.reject(.loadShed)
                    throw Abort(.serviceUnavailable, headers: ["Retry-After": "2"], reason: "relay is shedding load; retry shortly")
                }
                guard await services.registrations.isRegistered(auth.senderID) else {
                    throw Abort(.forbidden, reason: "sender is not a registered identity")
                }
                if await services.blocklist.isBanned(auth.senderID) {
                    throw Abort(.forbidden, reason: "this identity is banned")
                }
                guard FileManager.default.createFile(atPath: staged.path, contents: nil) else {
                    throw Abort(.internalServerError, reason: "could not stage the upload")
                }
                let writeHandle = try await fileIO.openFile(path: staged.path, mode: .write, eventLoop: loop).get()
                handle = writeHandle
                let counter = ByteCounter()
                let done = loop.makePromise(of: Void.self)
                loop.execute {
                    req.body.drain { result -> EventLoopFuture<Void> in
                        switch result {
                        case .buffer(let buffer):
                            let bytes = Data(buffer.readableBytesView)
                            counter.add(bytes.count)
                            guard counter.written <= maxBytes else {
                                let tooLarge = Abort(.payloadTooLarge, reason: "blob exceeds RELAY_MAX_BLOB_BYTES (\(maxBytes) bytes)")
                                done.fail(tooLarge)
                                return loop.makeFailedFuture(tooLarge)
                            }
                            hash.update(bytes)
                            return fileIO.write(fileHandle: writeHandle, buffer: buffer, eventLoop: loop)
                        case .end:
                            done.succeed(())
                            return loop.makeSucceededFuture(())
                        case .error(let error):
                            done.fail(error)
                            return loop.makeFailedFuture(error)
                        }
                    }
                }
                try await done.futureResult.get()
                try handle?.close()
                handle = nil
                guard counter.written > 0 else {
                    throw Abort(.badRequest, reason: "empty blob body")
                }
                let now = Date()
                let expiresAt: Date? = auth.ttlSeconds.map { seconds in
                    let capped = min(seconds, services.config.ttlDays * 86_400)
                    return now.addingTimeInterval(Double(capped))
                }
                if auth.resumable {
                    let total = auth.total ?? 0
                    guard auth.offset + counter.written <= total else {
                        throw Abort(.badRequest, reason: "chunk at offset \(auth.offset) + \(counter.written) exceeds X-Chat-Upload-Total \(total)")
                    }
                    if auth.complete, auth.offset + counter.written != total {
                        throw Abort(.badRequest, reason: "complete chunk must end exactly at X-Chat-Upload-Total \(total) (would end at \(auth.offset + counter.written))")
                    }
                    let newOffset: Int
                    do {
                        newOffset = try await services.blobs.appendUpload(id: id, from: staged, at: auth.offset, maxBytes: total)
                    } catch BlobError.offsetMismatch(let expected) {
                        throw Abort(.conflict, reason: "upload offset mismatch; server has \(expected) bytes")
                    }
                    try? FileManager.default.removeItem(at: staged)
                    if !auth.complete {
                        guard newOffset < total else {
                            throw Abort(.badRequest, reason: "upload already complete; resend with X-Chat-Upload-Complete: 1")
                        }
                        promise.succeed(Response(
                            status: .accepted,
                            headers: ["X-Chat-Upload-Offset": String(newOffset)]
                        ))
                        return
                    }
                    guard newOffset == total else {
                        throw Abort(.badRequest, reason: "upload incomplete: have \(newOffset) of \(total) bytes")
                    }
                    let wholeHash = try await services.blobs.uploadSHA256(id: id)
                    guard wholeHash == auth.sha256 else {
                        await services.blobs.discardUpload(id: id)
                        throw Abort(.badRequest, reason: "content SHA-256 does not match X-Chat-Content-SHA256")
                    }
                    try await services.blobs.adopt(
                        id: id,
                        staged: services.blobs.uploadURL(for: id),
                        size: total,
                        maxBytes: maxBytes,
                        owner: auth.senderID,
                        at: now,
                        recipient: auth.recipientID,
                        sha256: auth.sha256,
                        expiresAt: expiresAt,
                        oneShot: auth.oneShot
                    )
                    services.metrics.increment(.blobUploads)
                    promise.succeed(Response(status: .created, headers: ["X-Chat-Upload-Offset": String(total)]))
                    return
                }
                guard hash.finalizeHex() == auth.sha256 else {
                    throw Abort(.badRequest, reason: "content SHA-256 does not match X-Chat-Content-SHA256")
                }
                try await services.blobs.adopt(
                    id: id,
                    staged: staged,
                    size: counter.written,
                    maxBytes: maxBytes,
                    owner: auth.senderID,
                    at: now,
                    recipient: auth.recipientID,
                    sha256: auth.sha256,
                    expiresAt: expiresAt,
                    oneShot: auth.oneShot
                )
                services.metrics.increment(.blobUploads)
                promise.succeed(Response(status: .created, headers: ["X-Chat-Upload-Offset": String(counter.written)]))
            } catch {
                try? handle?.close()
                try? FileManager.default.removeItem(at: staged)
                services.metrics.increment(.blobUploadsRejected)
                switch error {
                case BlobError.quotaExceeded, BlobError.storageFull, is AbortError:
                    break
                default:
                    services.logger.error("blob upload failed", metadata: ["error": "\(error)"])
                }
                promise.fail(mapBlobError(error))
            }
        }
        return promise.futureResult
    }

    // MARK: Signed contact-card hosting (short links)

    app.put("card", ":routingID") { req async throws -> Response in
        let routingID = req.parameters.get("routingID") ?? ""
        guard RoutingID.isValid(routingID) else {
            throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
        }
        let raw = req.body.data.map { Data($0.readableBytesView) } ?? Data()
        guard !raw.isEmpty, raw.count <= 16_384 else {
            throw Abort(.badRequest, reason: "card body must be 1...16384 bytes")
        }
        guard let senderB64 = req.headers.first(name: "X-Chat-Sender"),
              let bundle = IdentityPublicBundle(base64: senderB64),
              Fingerprint.routingID(for: bundle) == routingID,
              let sigB64 = req.headers.first(name: "X-Chat-Sig"),
              let sig = Data(base64Encoded: sigB64) else {
            throw Abort(.unauthorized, reason: "X-Chat-Sender must match the card identity and X-Chat-Sig is required")
        }
        let sha = Hashing.sha256Hex(raw)
        guard bundle.verify(signature: sig, over: Data("PUT-CARD:\(routingID):\(sha)".utf8)) else {
            throw Abort(.unauthorized, reason: "invalid card signature")
        }
        let card: ContactCard
        do {
            card = try JSONDecoder().decode(ContactCard.self, from: raw)
            try card.validate()
        } catch {
            throw Abort(.badRequest, reason: "card JSON invalid: \(error)")
        }
        guard card.identity.map({ Fingerprint.routingID(for: $0) }) == routingID else {
            throw Abort(.badRequest, reason: "card pub does not match routingID")
        }
        guard await services.registrations.isRegistered(routingID) else {
            throw Abort(.forbidden, reason: "identity is not registered")
        }
        guard !(await services.blocklist.isBanned(routingID)) else {
            throw Abort(.forbidden, reason: "this identity is banned")
        }
        try await services.cards.put(routingID: routingID, body: raw)
        services.metrics.increment(.cardsPublished)
        let url = "\(services.config.effectivePublicURL)/c/\(routingID)"
        return try json(CardPublishResponse(url: url, routingID: routingID, updatedAt: Date()))
    }

    for cardRoute in ["c", "card"] {
        app.get(.constant(cardRoute), ":routingID") { req async throws -> Response in
            let routingID = req.parameters.get("routingID") ?? ""
            guard RoutingID.isValid(routingID) else {
                throw Abort(.badRequest, reason: "routingID must be 64 lowercase hex characters")
            }
            guard let body = await services.cards.get(routingID: routingID) else {
                throw Abort(.notFound, reason: "no card hosted for this identity")
            }
            services.metrics.increment(.cardsFetched)
            return Response(
                status: .ok,
                headers: [
                    "Content-Type": "application/json",
                    "Cache-Control": "public, max-age=60",
                ],
                body: .init(data: body)
            )
        }
    }

    // MARK: WebSocket (PLAN §7 relay protocol)

    app.webSocket("ws", maxFrameSize: .init(integerLiteral: services.config.maxMessageBytes)) { req, ws in
        if services.config.heartbeatIntervalSeconds > 0 {
            ws.pingInterval = .seconds(Int64(services.config.heartbeatIntervalSeconds))
        }
        let hub = services.hub
        let socket = VaporClientSocket(ws: ws, peer: clientIP(req, config: services.config))
        Task {
            await hub.accept(socket: socket)
            socket.startConsumer(hub: hub)
        }
        ws.onText { _, text in
            socket.framePump.enqueue(Data(text.utf8))
        }
        ws.onBinary { _, buffer in
            socket.framePump.enqueue(Data(buffer.readableBytesView))
        }
        ws.onClose.whenComplete { _ in
            Task { await socket.close(); await hub.disconnect(socket: socket) }
        }
    }

    // MARK: Signed HTTP fallback API (WebSocket-blocked networks / integrations)

    try registerHTTPAPI(app, services: services)
}

// MARK: - Blob auth + streaming hash helpers

struct BlobPutAuth {
    let senderID: String
    let recipientID: String
    let sha256: String
    let ttlSeconds: Int?
    let oneShot: Bool
    /// Resumable-upload fields. `resumable == false` is the single-shot app
    /// upload: offset 0, complete true, total implicit = body length.
    let resumable: Bool
    let offset: Int
    let total: Int?
    let complete: Bool
}

/// Verify the upload headers.
/// Single-shot signature string:
///   `PUT:<id>:<sha256>:<recipientRoutingID>:<ttlSeconds-or-0>:<oneShot 0|1>`
/// Resumable (requires X-Chat-Offset + X-Chat-Upload-Total + X-Chat-Upload-Complete):
///   `PUTR:<id>:<sha256>:<recipientRoutingID>:<ttlSeconds-or-0>:<oneShot 0|1>:<offset>:<total>:<complete 0|1>`
func parseBlobPutAuth(_ req: Request, id: String, config: RelayConfig) throws -> BlobPutAuth {
    guard let senderB64 = req.headers.first(name: "X-Chat-Sender"),
          let senderBundle = IdentityPublicBundle(base64: senderB64),
          let recipientB64 = req.headers.first(name: "X-Chat-Recipient"),
          let recipientBundle = IdentityPublicBundle(base64: recipientB64),
          let sha = req.headers.first(name: "X-Chat-Content-SHA256"),
          let sigB64 = req.headers.first(name: "X-Chat-Sig"),
          let sig = Data(base64Encoded: sigB64) else {
        throw Abort(.unauthorized, reason: "missing or invalid blob authentication headers")
    }
    let senderID = Fingerprint.routingID(for: senderBundle)
    let recipientID = Fingerprint.routingID(for: recipientBundle)
    guard RoutingID.isValid(senderID), RoutingID.isValid(recipientID) else {
        throw Abort(.unauthorized, reason: "malformed blob identity bundle")
    }
    let normalizedSHA = sha.lowercased()
    guard normalizedSHA.count == 64, normalizedSHA == sha, Data(hexString: normalizedSHA) != nil else {
        throw Abort(.badRequest, reason: "X-Chat-Content-SHA256 must be 64 lowercase hex characters")
    }
    var ttl: Int?
    if let rawTTL = req.headers.first(name: "X-Chat-TTL") {
        guard let value = Int(rawTTL), value > 0 else {
            throw Abort(.badRequest, reason: "X-Chat-TTL must be a positive integer number of seconds")
        }
        ttl = min(value, config.ttlDays * 86_400)
    }
    let oneShotRaw = req.headers.first(name: "X-Chat-One-Shot")?.lowercased()
    let oneShot = oneShotRaw == "1" || oneShotRaw == "true"

    let offsetRaw = req.headers.first(name: "X-Chat-Offset")
    let totalRaw = req.headers.first(name: "X-Chat-Upload-Total")
    let completeRaw = req.headers.first(name: "X-Chat-Upload-Complete")
    let anyResumable = offsetRaw != nil || totalRaw != nil || completeRaw != nil
    var resumable = false
    var offset = 0
    var total: Int?
    var complete = true
    if anyResumable {
        guard let offsetRaw, let offsetValue = Int(offsetRaw), offsetValue >= 0,
              let totalRaw, let totalValue = Int(totalRaw), totalValue > 0,
              let completeRaw else {
            throw Abort(.badRequest, reason: "resumable upload requires X-Chat-Offset, X-Chat-Upload-Total and X-Chat-Upload-Complete")
        }
        guard totalValue <= config.maxBlobBytes else {
            throw Abort(.payloadTooLarge, reason: "blob size \(totalValue) exceeds RELAY_MAX_BLOB_BYTES (\(config.maxBlobBytes) bytes)")
        }
        let completeLower = completeRaw.lowercased()
        guard completeLower == "1" || completeLower == "true" || completeLower == "0" || completeLower == "false" else {
            throw Abort(.badRequest, reason: "X-Chat-Upload-Complete must be 0/1 or true/false")
        }
        resumable = true
        offset = offsetValue
        total = totalValue
        complete = completeLower == "1" || completeLower == "true"
    }

    let signing: String
    if resumable {
        signing = "PUTR:\(id):\(normalizedSHA):\(recipientID):\(ttl ?? 0):\(oneShot ? 1 : 0):\(offset):\(total ?? 0):\(complete ? 1 : 0)"
    } else {
        signing = "PUT:\(id):\(normalizedSHA):\(recipientID):\(ttl ?? 0):\(oneShot ? 1 : 0)"
    }
    guard senderBundle.verify(signature: sig, over: Data(signing.utf8)) else {
        throw Abort(.unauthorized, reason: "invalid blob upload signature")
    }
    return BlobPutAuth(
        senderID: senderID, recipientID: recipientID, sha256: normalizedSHA,
        ttlSeconds: ttl, oneShot: oneShot, resumable: resumable,
        offset: offset, total: total, complete: complete
    )
}

/// Verify GET/ACK headers (`X-Chat-Sender` bundle + `X-Chat-Sig` over
/// `"<action>:<id>"`) and return the requester's routing ID.
func blobAccessIdentity(_ req: Request, action: String, id: String, services: RelayServices) throws -> String {
    guard let senderB64 = req.headers.first(name: "X-Chat-Sender"),
          let bundle = IdentityPublicBundle(base64: senderB64),
          let sigB64 = req.headers.first(name: "X-Chat-Sig"),
          let sig = Data(base64Encoded: sigB64) else {
        throw Abort(.unauthorized, reason: "missing X-Chat-Sender / X-Chat-Sig")
    }
    let routingID = Fingerprint.routingID(for: bundle)
    guard RoutingID.isValid(routingID) else {
        throw Abort(.unauthorized, reason: "malformed sender bundle")
    }
    guard bundle.verify(signature: sig, over: Data("\(action):\(id)".utf8)) else {
        throw Abort(.unauthorized, reason: "invalid blob access signature")
    }
    return routingID
}

final class StreamingSHA256: @unchecked Sendable {
    private let lock = NSLock()
    private var stream = SHA256Stream()

    func update(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        stream.update(data)
    }

    func finalizeHex() -> String {
        lock.lock(); defer { lock.unlock() }
        return stream.finalizeHex()
    }
}

/// Per-connection inbound frame queue. One consumer task hands frames to the
/// hub strictly in order; a connection that outruns the in-flight buffer is
/// closed with a rate error instead of growing memory without bound.
final class FrameChannel: @unchecked Sendable {
    let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let capacity: Int
    private let lock = NSLock()
    private var inFlight = 0
    private var overflow = false

    init(capacity: Int = 256) {
        self.capacity = capacity
        var continuation: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { continuation = $0 }
        self.continuation = continuation
    }

    var isOverflowed: Bool {
        lock.lock(); defer { lock.unlock() }
        return overflow
    }

    func enqueue(_ frame: Data) {
        lock.lock()
        guard !overflow else { lock.unlock(); return }
        inFlight += 1
        if inFlight > capacity {
            overflow = true
            lock.unlock()
            continuation.finish()
            return
        }
        lock.unlock()
        continuation.yield(frame)
    }

    /// Called by the consumer once a frame has been handled.
    func processed() {
        lock.lock(); inFlight -= 1; lock.unlock()
    }

    /// End the stream (connection closed).
    func finish() {
        continuation.finish()
    }
}

enum VaporSocketError: Error {
    case writeTimeout
}

/// Adapts a Vapor `WebSocket` to the hub's transport-agnostic `ClientSocket`.
final class VaporClientSocket: ClientSocket, @unchecked Sendable {
    let connectionID = UUID().uuidString
    let peer: String
    let framePump = FrameChannel()

    private let ws: WebSocket
    private var consumer: Task<Void, Never>?

    init(ws: WebSocket, peer: String) {
        self.ws = ws
        self.peer = peer
    }

    /// Start the ordered frame consumer (once, from the route handler).
    func startConsumer(hub: WebSocketHub) {
        consumer = Task { [hub, pump = framePump, weak self] in
            guard let socket = self else { return }
            for await frame in pump.stream {
                if pump.isOverflowed { break }
                await hub.handleFrame(frame, from: socket)
                pump.processed()
            }
            if pump.isOverflowed {
                try? await socket.send(RelayErrorFrame.rate.frame(detail: "inbound buffer exceeded").encoded())
                await socket.close()
                await hub.disconnect(socket: socket)
            }
        }
    }

    /// Send and await write completion, bounded by an event-loop timeout —
    /// `promise: nil` meant routing never learned a socket had died.
    func send(_ data: Data) async throws {
        let promise = ws.eventLoop.makePromise(of: Void.self)
        let timeout = ws.eventLoop.scheduleTask(in: .seconds(10)) {
            promise.fail(VaporSocketError.writeTimeout)
        }
        promise.futureResult.whenComplete { _ in timeout.cancel() }
        ws.send(data, promise: promise)
        try await promise.futureResult.get()
    }

    func close() async {
        framePump.finish()
        consumer?.cancel()
        try? await ws.close()
    }
}

// MARK: - Response / request bodies

struct HealthResponse: Content {
    let ok: Bool
    let version: Int
}

struct ReadinessResponse: Codable {
    let ready: Bool
    let reasons: [String]
}

struct AdminInboxDepth: Codable {
    let routingID: String
    let count: Int
}

struct AdminBan: Codable {
    let routingID: String
    let reason: String
    let createdAt: Date
    let expiresAt: Date?
}

struct AdminStats: Codable {
    let uptimeSeconds: Int
    let sessions: Int
    let connectedIdentities: Int
    let registrations: Int
    let inboxDepth: [AdminInboxDepth]
    let inboxBytes: Int64
    let blobBytes: Int64
    let freeBytes: Int64?
    let bans: [AdminBan]
    let signedChallenge: Bool
    let powDifficulty: Int
    let metrics: RelayMetrics.Snapshot
    let draining: Bool
    let blocks: Int
    let reportsOpen: Int
}

struct AdminBanRequest: Decodable {
    let routingID: String
    let reason: String?
    let durationSeconds: Double?
}

struct AdminBanResult: Codable {
    let routingID: String
    let banned: Bool
    let closedSessions: Int
    let expiresAt: Date?
}

struct AdminShadowBanResult: Codable {
    let routingID: String
    let shadowBanned: Bool
}

struct AdminPanicResult: Codable {}

struct AdminDrainResult: Codable {
    let draining: Bool
    let closedSessions: Int
}

struct AdminSettingsRequest: Decodable {
    let powDifficulty: Int?
    let inboxEviction: String?
}

struct AdminSettingsResponse: Codable {
    let powDifficulty: Int
    let inboxEviction: String
    let draining: Bool
}

struct AdminConfigResponse: Codable {
    let relayURL: String
    let limits: RelayLimits
    let unknownSenderPolicy: String
    let requestMaxInbox: Int
    let requestMaxPerSender: Int
    let requestTTLHours: Int
    let pushGatewayConfigured: Bool
    let turnConfigured: Bool
    let adminTokenConfigured: Bool
    let adminReadTokenConfigured: Bool
    let metricsPublic: Bool
    let draining: Bool
    let inboxEviction: String
    let schemaVersion: Int
}

struct AdminSessionsResponse: Codable {
    let sessions: [String]
    let count: Int
}

struct QuotaOverrideRequest: Decodable {
    let maxInbox: Int?
    let maxInboxBytes: Int64?
    let maxPerSenderUnacked: Int?
    let dailyMessageLimit: Int?
}

struct AdminReportResolveResult: Codable {
    let id: String
    let status: String
}

struct AdminRotateResult: Codable {
    let sender: String
    let routingID: String
    let chainLength: Int
}

struct CardPublishResponse: Codable {
    let url: String
    let routingID: String
    let updatedAt: Date
}

struct UploadStatusResponse: Codable {
    let offset: Int
}

struct PruneResult: Codable {
    let inbox: Int
    let blobs: Int
    let rateBuckets: Int
}

struct RegisterRequestBody: Codable {
    let pub: String
    let sig: String
}

struct RegisterResponse: Content {
    let ok: Bool
    let routingID: String
}

// MARK: - HTTP nonce store (signed fallback API)

/// Tracks recently seen HTTP request nonces to reject replays inside the
/// signature timestamp window (5 minutes). In-memory per process; a restart
/// simply clears the window.
public actor HTTPNonceStore {
    private var seen: [String: Date] = [:]

    public init() {}

    public func accept(identity: String, nonce: String, now: Date = Date()) -> Bool {
        // Prune entries older than the replay window on each use.
        let cutoff = now.addingTimeInterval(-600)
        if seen.count > 10_000 {
            seen = seen.filter { $0.value > cutoff }
        }
        let key = identity + ":" + nonce
        if let at = seen[key], at > cutoff { return false }
        seen[key] = now
        return true
    }
}

/// Running byte total for a streaming upload, touched only on the event loop.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var written: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func add(_ bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        count += bytes
    }
}

/// Translate store failures into HTTP statuses.
private func mapBlobError(_ error: Error) -> Error {
    switch error {
    case BlobError.invalidID:
        return Abort(.badRequest, reason: "blob id must be a canonical UUID")
    case BlobError.tooLarge(let size, let limit):
        return Abort(.payloadTooLarge, reason: "blob size \(size) exceeds limit \(limit)")
    case BlobError.quotaExceeded(let limit):
        return Abort(.insufficientStorage, reason: "blob quota for this identity (\(limit) bytes) exceeded")
    case BlobError.storageFull:
        return Abort(.insufficientStorage, reason: "relay storage is nearly full")
    case BlobError.offsetMismatch(let expected):
        return Abort(.conflict, reason: "upload offset mismatch; server has \(expected) bytes")
    case BlobError.ioFailure(let why):
        return Abort(.internalServerError, reason: "blob storage error: \(why)")
    default:
        return error
    }
}

func json<T: Encodable>(_ value: T, status: HTTPResponseStatus = .ok) throws -> Response {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return Response(status: status, headers: ["Content-Type": "application/json"], body: .init(data: try encoder.encode(value)))
}

/// Admin roles: the primary `RELAY_ADMIN_TOKEN` is read/write; the optional
/// `RELAY_ADMIN_READ_TOKEN` may only call read-only endpoints and `/metrics`.
enum AdminRole {
    case read
    case write
}

/// True when the request carries a token sufficient for `role`.
func authorize(_ req: Request, _ services: RelayServices, role: AdminRole = .write) -> Bool {
    guard let presented = req.headers.first(name: "X-Admin-Token") else { return false }
    if let expected = services.config.adminToken, !expected.isEmpty,
       constantTimeEquals(Data(expected.utf8), Data(presented.utf8)) {
        return true
    }
    if role == .read, let readToken = services.config.adminReadToken, !readToken.isEmpty,
       constantTimeEquals(Data(readToken.utf8), Data(presented.utf8)) {
        return true
    }
    return false
}

/// XOR-fold comparison that does not short-circuit on the first mismatch.
func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for (x, y) in zip(a, b) { difference |= x ^ y }
    return difference == 0
}

/// Middleware guarding `/admin/*` (role-aware).
struct AdminGuard: AsyncMiddleware {
    let services: RelayServices
    let role: AdminRole

    init(services: RelayServices, role: AdminRole = .write) {
        self.services = services
        self.role = role
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard authorize(request, services, role: role) else {
            throw Abort(.unauthorized, reason: "set X-Admin-Token to RELAY_ADMIN_TOKEN")
        }
        return try await next.respond(to: request)
    }
}

// MARK: Client IP resolution (PLAN-v5 §5.3)

/// Resolve the real client IP. When the TCP peer is a trusted proxy (loopback
/// and private ranges by default, plus `RELAY_TRUSTED_PROXIES` prefixes), the
/// `X-Forwarded-For` first hop is honored — without this, every client behind
/// Caddy or Funnel shares one rate-limit identity.
func clientIP(_ req: Request, config: RelayConfig) -> String {
    let remote = req.remoteAddress?.ipAddress ?? "unknown"
    guard isTrustedProxy(remote, config) else { return remote }
    if let forwarded = req.headers.first(name: "X-Forwarded-For") {
        let first = forwarded.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if !first.isEmpty { return first }
    }
    return remote
}
