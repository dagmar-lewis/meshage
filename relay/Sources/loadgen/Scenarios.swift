import Foundation
import MeshCore
import NIOCore

/// One pass/fail assertion (PLAN-v5 §5.7 criteria, thresholds overridable).
struct Check: Codable {
    let name: String
    let ok: Bool
    let detail: String
}

/// Everything a scenario needs: resolved parameters, shared stats, the admin
/// surface and the wire settings every client dials with.
struct RunContext {
    let config: LoadGenConfig.Resolved
    let raw: LoadGenConfig
    let wire: WireConfig
    let stats: RunStats
    let e2e: SendClock
    let admin: AdminClient
    let group: any EventLoopGroup
}

typealias ScenarioResult = (results: [(name: String, value: String)], checks: [Check])

/// N fresh virtual clients with their own identities.
func makeClients(_ count: Int, indexOffset: Int = 0, context: RunContext) -> [VirtualClient] {
    (0..<count).map {
        VirtualClient(index: indexOffset + $0, wire: context.wire, stats: context.stats, e2e: context.e2e)
    }
}

/// Connect every client (bounded by `--concurrency`); returns how many got
/// through the signed-hello handshake.
func connectAll(_ clients: [VirtualClient], context: RunContext) async -> Int {
    await withBoundedConcurrency(clients.count, limit: context.config.concurrency) { index in
        do {
            try await clients[index].connect(xff: context.raw.xff, clients: context.config.clients)
        } catch {
            context.stats.add("connectFailures")
        }
    }
    return clients.filter { $0.isAuthenticated }.count
}

func closeAll(_ clients: [VirtualClient]) async {
    await withDiscardingTaskGroup { group in
        for client in clients {
            group.addTask { await client.close() }
        }
    }
}

func check(_ name: String, _ ok: Bool, _ detail: String) -> Check {
    Check(name: name, ok: ok, detail: detail)
}

// MARK: - S1 idle (PLAN-v5 §5.7: connections hold, sessions evict after)

/// N authenticated connections, no traffic. Reports achieved connections and
/// connect latency; after the clients vanish, polls `/admin/stats` until
/// `sessions` is back to ~0.
func runS1(_ context: RunContext) async -> ScenarioResult {
    let clients = makeClients(context.config.clients, context: context)

    let connectStarted = ContinuousClock.now
    let achieved = await connectAll(clients, context: context)
    let connectSeconds = elapsed(since: connectStarted)

    if context.config.duration > 0 {
        try? await Task.sleep(for: .seconds(context.config.duration))
    }
    let closeStarted = ContinuousClock.now
    await closeAll(clients)
    let closeSeconds = elapsed(since: closeStarted)

    // PLAN §5.7: all sessions evicted within 90 s after clients vanish.
    let drainSeconds = await pollSessionsDrained(
        admin: context.admin,
        target: 0,
        timeout: .seconds(context.raw.drainTimeout)
    )

    let connect = context.stats.summary("connect")
    var results: [(String, String)] = [
        ("clients_requested", "\(context.config.clients)"),
        ("clients_connected", "\(achieved)"),
        ("connect_wall_s", String(format: "%.1f", connectSeconds)),
        ("connect_p50_ms", ms(connect.p50Ms)),
        ("connect_p95_ms", ms(connect.p95Ms)),
        ("connect_p99_ms", ms(connect.p99Ms)),
        ("hold_s", String(format: "%.1f", context.config.duration)),
        ("disconnect_wall_s", String(format: "%.1f", closeSeconds)),
    ]
    if let drainSeconds {
        results.append(("sessions_drained_after_s", String(format: "%.1f", drainSeconds)))
    } else if context.raw.adminToken != nil {
        results.append(("sessions_drained_after_s", "DID NOT DRAIN within \(Int(context.raw.drainTimeout)) s"))
    } else {
        results.append(("sessions_drained_after_s", "n/a (no --admin-token)"))
    }

    var checks = [
        check("connections", achieved == context.config.clients, "\(achieved)/\(context.config.clients) authenticated in \(String(format: "%.1f", connectSeconds)) s"),
        check("connect-p95", Double(connect.p95Ms) < context.raw.connectP95Ms, "p95 \(ms(connect.p95Ms)) ms < \(Int(context.raw.connectP95Ms)) ms"),
    ]
    if context.raw.adminToken != nil {
        checks.append(check(
            "sessions-drained",
            drainSeconds != nil,
            drainSeconds.map { "sessions back to 0 in \(String(format: "%.1f", $0)) s (< \(Int(context.raw.drainTimeout)) s)" }
                ?? "sessions did not drain within \(Int(context.raw.drainTimeout)) s"
        ))
    }
    return (results, checks)
}

// MARK: - S2 chat (PLAN-v5 §5.7: senders x rate, p95, zero loss)

/// Each client sends to its ring neighbour at `--rate` and measures the time
/// until `relayReceived` (the durability confirmation). Rate-limit rejections
/// are reported separately; every other error breaks the pass criteria.
func runS2(_ context: RunContext) async -> ScenarioResult {
    let clients = makeClients(context.config.clients, context: context)
    let achieved = await connectAll(clients, context: context)
    let duration = context.config.duration
    let rate = context.config.rate
    let interval = rate > 0 ? 60.0 / rate : 0

    let sendStarted = ContinuousClock.now
    if rate > 0, duration > 0 {
        await withBoundedConcurrency(clients.count, limit: context.config.concurrency) { index in
            let client = clients[index]
            let peer = clients[(index + 1) % clients.count]
            // One global send window; ticks are staggered so N clients do not
            // fire on the same instant.
            let end = ContinuousClock.now + .seconds(duration)
            let offset = Double(index) * interval / Double(max(clients.count, 1))
            if offset > 0 {
                try? await Task.sleep(for: .nanoseconds(Int64(offset * 1_000_000_000)))
            }
            while ContinuousClock.now < end {
                do {
                    try await client.send(to: peer.bundle, bodyBytes: context.raw.msgBytes)
                } catch {
                    context.stats.add("sendWriteFailures")
                }
                try? await Task.sleep(for: .nanoseconds(Int64(interval * 1_000_000_000)))
            }
        }
    }
    // Grace for in-flight relayReceived frames before declaring loss.
    await settle(seconds: min(2.0, context.raw.timeout))
    let wallSeconds = elapsed(since: sendStarted)
    let lost = clients.reduce(0) { $0 + $1.outstandingSends }
    await closeAll(clients)

    let latency = context.stats.summary("relayReceived")
    let e2e = context.stats.summary("endToEnd")
    let confirmed = context.stats.counter("sendConfirmed")
    let attempts = context.stats.counter("sendAttempts")
    let rateErrors = context.stats.counter("rateErrors")
    let nonRateErrors = context.stats.counter("nonRateErrors")
    let throughput = wallSeconds > 0 ? Double(confirmed) / wallSeconds : 0

    let results: [(String, String)] = [
        ("clients", "\(achieved)/\(context.config.clients)"),
        ("rate_per_client_per_min", String(format: "%.0f", rate)),
        ("duration_s", String(format: "%.1f", wallSeconds)),
        ("sends", "\(attempts)"),
        ("confirmed_relayReceived", "\(confirmed)"),
        ("rate_limit_rejected", "\(rateErrors)"),
        ("non_rate_errors", "\(nonRateErrors)"),
        ("lost_no_confirmation", "\(lost)"),
        ("throughput_msg_per_s", String(format: "%.1f", throughput)),
        ("relayReceived_p50_ms", ms(latency.p50Ms)),
        ("relayReceived_p95_ms", ms(latency.p95Ms)),
        ("relayReceived_p99_ms", ms(latency.p99Ms)),
        ("relayReceived_max_ms", ms(latency.maxMs)),
        ("endToEnd_p95_ms", ms(e2e.p95Ms)),
    ]

    let checks = [
        check("zero-non-rate-errors", nonRateErrors == 0, "\(nonRateErrors) non-rate relayError frames (rate rejections: \(rateErrors), reported separately)"),
        check("zero-loss", lost == 0, "\(lost) sends never confirmed within the grace window (\(confirmed) confirmed)"),
        check("relayReceived-p95", Double(latency.p95Ms) < context.raw.receivedP95Ms && latency.count > 0, "p95 \(ms(latency.p95Ms)) ms < \(Int(context.raw.receivedP95Ms)) ms over \(latency.count) confirmations"),
    ]
    return (results, checks)
}

// MARK: - S3 reconnect storm (PLAN-v5 §5.7: reconnect within 10 s, drain 30 s)

/// All clients connect, receive mail they do NOT ack, drop simultaneously,
/// reconnect within a short window, then drain (fetch paging + batched acks).
func runS3(_ context: RunContext) async -> ScenarioResult {
    let clients = makeClients(context.config.clients, context: context)
    let achieved = await connectAll(clients, context: context)

    // Mail that must survive the storm: the peer buffers it without acking —
    // exactly the §4.2 shape where a device dies after delivery, before save.
    for client in clients { client.holdAcks(true) }
    await withBoundedConcurrency(clients.count, limit: context.config.concurrency) { index in
        let peer = clients[(index + 1) % clients.count]
        do {
            try await clients[index].send(to: peer.bundle, bodyBytes: context.raw.msgBytes)
        } catch {
            context.stats.add("sendWriteFailures")
        }
    }
    await settle(seconds: 1) // live delivery lands on the peer sockets

    let dropStarted = ContinuousClock.now
    await closeAll(clients)
    let dropSeconds = elapsed(since: dropStarted)

    let reconnectStarted = ContinuousClock.now
    let reconnected = await connectAll(clients, context: context)
    let reconnectSeconds = elapsed(since: reconnectStarted)

    for client in clients { client.holdAcks(false) }
    let drainStarted = ContinuousClock.now
    let allDrained = await pollUntil(timeout: .seconds(context.config.drainBudget), interval: .milliseconds(50)) {
        clients.allSatisfy { $0.isDrained }
    }
    let drainSeconds = elapsed(since: drainStarted)
    if !allDrained {
        // Failure diagnostics: dump every client that never settled.
        for client in clients where !client.isDrained {
            print("STUCK client \(client.index): \(client.debugState)")
        }
    }
    await closeAll(clients)

    let results: [(String, String)] = [
        ("clients", "\(achieved) connected / \(reconnected) reconnected"),
        ("drop_wall_s", String(format: "%.1f", dropSeconds)),
        ("reconnect_wall_s", String(format: "%.1f", reconnectSeconds)),
        ("reconnect_window_s", String(format: "%.1f", context.raw.reconnectWindow)),
        ("drain_wall_s", String(format: "%.1f", drainSeconds)),
        ("drain_budget_s", String(format: "%.0f", context.config.drainBudget)),
        ("drained", allDrained ? "yes" : "NO"),
        ("rate_errors", "\(context.stats.counter("rateErrors"))"),
        ("non_rate_errors", "\(context.stats.counter("nonRateErrors"))"),
        ("duplicate_deliveries", "\(context.stats.counter("duplicateDeliveries"))"),
    ]

    let checks = [
        check("reconnect", reconnected == context.config.clients && reconnectSeconds < context.raw.reconnectWindow, "\(reconnected)/\(context.config.clients) reconnected in \(String(format: "%.1f", reconnectSeconds)) s (< \(String(format: "%.0f", context.raw.reconnectWindow)) s window)"),
        check("drain", allDrained && drainSeconds < context.config.drainBudget, "inboxes drained in \(String(format: "%.1f", drainSeconds)) s (< \(String(format: "%.0f", context.config.drainBudget)) s)"),
        check("no-rate-errors", context.stats.counter("rateErrors") == 0, "\(context.stats.counter("rateErrors")) rate rejections"),
        check("no-non-rate-errors", context.stats.counter("nonRateErrors") == 0, "\(context.stats.counter("nonRateErrors")) non-rate errors"),
    ]
    return (results, checks)
}

// MARK: - S4 backlog (PLAN-v5 §5.7: queue offline, drain, zero loss)

/// Queue `--backlog` envelopes per OFFLINE recipient, then connect all
/// recipients and drain via cursor paging + acks. Verifies every queued
/// envelope id was received (at least once — dedupe counts duplicates
/// separately) and acked (a fully drained inbox proves the relay deleted it).
func runS4(_ context: RunContext) async -> ScenarioResult {
    let senderCount = context.config.clients
    let recipientCount = context.config.recipients
    let backlog = context.raw.backlog

    // Recipients exist before any send, and stay offline: no sockets yet.
    let recipients = (0..<recipientCount).map {
        VirtualClient(
            index: senderCount + $0,
            keystore: SoftwareIdentityKeystore(),
            wire: context.wire,
            stats: context.stats,
            e2e: context.e2e
        )
    }
    let senders = makeClients(senderCount, context: context)
    let achieved = await connectAll(senders, context: context)

    // Phase 1 — queue the backlog while every recipient is offline.
    let queueStarted = ContinuousClock.now
    let respectLimits = !context.raw.ignoreLimits
    await withBoundedConcurrency(senderCount, limit: context.config.concurrency) { index in
        let sender = senders[index]
        // Pacing that respects the relay's default buckets: each simulated
        // source IP gets a 60-token burst refilled at 1/s (per-IP backstop),
        // so once past the burst the send pace is ~1/s per sender.
        var sent = 0
        for recipientIndex in stride(from: index, to: recipientCount, by: max(senderCount, 1)) {
            let recipient = recipients[recipientIndex]
            for _ in 0..<backlog {
                if respectLimits, sent >= 60 {
                    try? await Task.sleep(for: .seconds(1.05))
                }
                do {
                    try await sender.send(to: recipient.bundle, bodyBytes: context.raw.msgBytes)
                } catch {
                    context.stats.add("sendWriteFailures")
                }
                sent += 1
            }
        }
    }
    await settle(seconds: 1) // relayReceived / relayError frames settle
    let queueSeconds = elapsed(since: queueStarted)
    await closeAll(senders)

    // Phase 2 — recipients come online and drain (fetch paging + acks).
    let drainStarted = ContinuousClock.now
    let recipientsConnected = await connectAll(recipients, context: context)
    let allDrained = await pollUntil(timeout: .seconds(context.config.drainBudget), interval: .milliseconds(50)) {
        recipients.allSatisfy { $0.isDrained }
    }
    let drainSeconds = elapsed(since: drainStarted)
    await closeAll(recipients)

    // Phase 3 — exactly-once-or-more: every queued id received, and the
    // relay's inbox emptied by the acks (drained = rows deleted).
    var receivedTotal = 0
    var duplicatesTotal = 0
    for recipient in recipients {
        let receipts = recipient.receipts
        receivedTotal += receipts.count
        duplicatesTotal += receipts.values.reduce(0, +) - receipts.count
    }
    // Ids the relay refused (rate/quota) were never queued — under
    // --ignore-limits that is the expected shape, so rejections are reported
    // separately and excluded from the loss count.
    let rejected = context.stats.counter("rateErrors") + context.stats.counter("nonRateErrors")
    let expected = recipientCount * backlog
    let missing = max(0, expected - receivedTotal - rejected)

    let results: [(String, String)] = [
        ("recipients", "\(recipientCount) (\(recipientsConnected) drained online)"),
        ("senders", "\(achieved)/\(senderCount)"),
        ("backlog_per_recipient", "\(backlog)"),
        ("queue_wall_s", String(format: "%.1f", queueSeconds)),
        ("drain_wall_s", String(format: "%.1f", drainSeconds)),
        ("drain_budget_s", String(format: "%.0f", context.config.drainBudget)),
        ("envelopes_delivered", "\(receivedTotal)"),
        ("expected_envelopes", "\(expected)"),
        ("missing", "\(missing)"),
        ("duplicate_deliveries", "\(duplicatesTotal)"),
        ("relay_rejections", "\(rejected)"),
        ("drained", allDrained ? "yes" : "NO"),
    ]

    let checks = [
        check("zero-loss", missing == 0, "\(missing) of \(expected) queued envelopes were never delivered (\(rejected) rejected by the relay)"),
        check("drain", allDrained && drainSeconds < context.config.drainBudget, "backlog drained in \(String(format: "%.1f", drainSeconds)) s (< \(String(format: "%.0f", context.config.drainBudget)) s)"),
        check("acks", allDrained, allDrained ? "every recipient's inbox emptied by acks" : "some inboxes never drained — acks incomplete"),
    ]
    return (results, checks)
}

// MARK: - S5 blobs (PLAN-v5 §5.7: concurrent signed PUT + GET, no 5xx)

/// `--uploads-per-client` PUT/GET cycles per identity against `/blob/:id`,
/// authenticated with the signed `X-Chat-Sender` / `X-Chat-Sig` headers.
func runS5(_ context: RunContext) async -> ScenarioResult {
    let uploaderCount = context.config.clients
    let rounds = context.raw.uploadsPerClient
    let blobBytes = context.config.blobBytes

    // Blob PUTs require a registered identity (Routes.swift checks
    // `registrations.isRegistered`); register each one signed, over HTTP.
    let keystores = (0..<uploaderCount).map { _ in SoftwareIdentityKeystore() }
    let registerStarted = ContinuousClock.now
    await withBoundedConcurrency(uploaderCount, limit: context.config.concurrency) { index in
        do {
            try await context.admin.register(keystores[index])
        } catch {
            context.stats.add("registerFailures")
        }
    }
    let registerSeconds = elapsed(since: registerStarted)

    // One random pattern per uploader, tiled to the payload size — the body
    // is opaque bytes; regenerating megabytes per round burns client CPU.
    let patterns = keystores.map { _ in
        randomBytes(count: min(max(blobBytes, 1), 65_536))
    }

    let uploadStarted = ContinuousClock.now
    let uploadsOK = Counter()
    let downloadsOK = Counter()
    let serverErrors = Counter()
    await withBoundedConcurrency(uploaderCount, limit: context.config.concurrency) { index in
        let keystore = keystores[index]
        let pattern = patterns[index]
        for _ in 0..<rounds {
            let id = UUID().uuidString.lowercased()
            let bytes = tiledBlob(pattern: pattern, count: blobBytes)
            let putStarted = ContinuousClock.now
            let putStatus: Int?
            do {
                putStatus = try await context.admin.putBlob(id: id, bytes: bytes, keystore: keystore)
            } catch {
                putStatus = nil
            }
            let putSeconds = elapsed(since: putStarted)
            if let putStatus {
                if putStatus >= 500 { serverErrors.increment() }
                if putStatus == 201 {
                    uploadsOK.increment()
                    context.stats.observe("blobPUT", seconds: putSeconds)
                } else {
                    context.stats.add("blobPUT.http\(putStatus)")
                }
            } else {
                context.stats.add("blobPUT.transportError")
            }

            guard putStatus == 201 else { continue }
            let getStarted = ContinuousClock.now
            let download: (status: Int, body: Data)?
            do {
                download = try await context.admin.getBlob(id: id, maxBytes: bytes.count)
            } catch {
                download = nil
            }
            let getSeconds = elapsed(since: getStarted)
            if let download {
                if download.status >= 500 { serverErrors.increment() }
                if download.status == 200, download.body.count == bytes.count {
                    downloadsOK.increment()
                    context.stats.observe("blobGET", seconds: getSeconds)
                } else {
                    context.stats.add("blobGET.mismatch.http\(download.status).bytes\(download.body.count)")
                }
            } else {
                context.stats.add("blobGET.transportError")
            }
        }
    }
    let wallSeconds = elapsed(since: uploadStarted)

    let put = context.stats.summary("blobPUT")
    let get = context.stats.summary("blobGET")
    let expected = uploaderCount * rounds
    let results: [(String, String)] = [
        ("uploaders", "\(uploaderCount)"),
        ("blob_bytes", "\(blobBytes)"),
        ("rounds_per_uploader", "\(rounds)"),
        ("register_wall_s", String(format: "%.1f", registerSeconds)),
        ("upload_wall_s", String(format: "%.1f", wallSeconds)),
        ("put_201", "\(uploadsOK.current)/\(expected)"),
        ("get_200_full_body", "\(downloadsOK.current)/\(expected)"),
        ("http_5xx", "\(serverErrors.current)"),
        ("put_p50_ms", ms(put.p50Ms)),
        ("put_p95_ms", ms(put.p95Ms)),
        ("get_p50_ms", ms(get.p50Ms)),
        ("get_p95_ms", ms(get.p95Ms)),
        ("bytes_stored", "\(uploadsOK.current * blobBytes)"),
    ]

    let latencyOK = max(put.p95Ms, get.p95Ms) < context.raw.blobP95Ms
        && (put.count + get.count) > 0
    let checks = [
        check("no-5xx", serverErrors.current == 0, "\(serverErrors.current) 5xx responses (PLAN §5.7: no 5xx)"),
        check("uploads", uploadsOK.current == expected, "\(uploadsOK.current)/\(expected) PUTs accepted (201)"),
        check("downloads", downloadsOK.current == expected, "\(downloadsOK.current)/\(expected) GETs returned the full body (200)"),
        check("blob-p95", latencyOK, "PUT p95 \(ms(put.p95Ms)) ms / GET p95 \(ms(get.p95Ms)) ms < \(Int(context.raw.blobP95Ms)) ms"),
    ]
    return (results, checks)
}

/// A body of `count` bytes built by tiling `pattern` (opaque to the relay).
private func tiledBlob(pattern: Data, count: Int) -> Data {
    guard count > 0 else { return Data() }
    guard !pattern.isEmpty else { return Data(repeating: 0, count: count) }
    var bytes = Data(capacity: count)
    while bytes.count < count {
        let remaining = count - bytes.count
        bytes.append(pattern.prefix(min(remaining, pattern.count)))
    }
    return bytes
}
