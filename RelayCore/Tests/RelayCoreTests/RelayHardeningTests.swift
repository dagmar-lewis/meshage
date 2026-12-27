import Crypto
import Foundation
import MeshCore
import Testing
@testable import RelayCore

/// Coverage for the relay feature expansion: sender/identity binding, byte and
/// per-sender quotas, quarantine/allowlist gate, status tombstones, batch,
/// push prefs, reports, shadow/temporary bans, drain, rotation, blob v2 metadata.
@Suite struct RelayHardeningTests {
    private func makeServices(
        dir: URL,
        mutate: @escaping (inout RelayConfig) -> Void = { _ in },
        push: PushNotifying? = nil,
        signed: Bool = true
    ) throws -> RelayCoreServices {
        try TestSupport.makeServices(dataDir: dir, mutate: mutate, push: push, signedChallenge: signed)
    }

    private func auth(_ hub: WebSocketHub, _ keystore: SoftwareIdentityKeystore) async throws -> MockClientSocket {
        let socket = MockClientSocket()
        await hub.accept(socket: socket)
        #expect(await socket.waitForFrames(1))
        let challenge = try Envelope.decode(await socket.frames[0])
        var hello = RelayHandshake.hello(nonce: challenge.body ?? Data(), sender: keystore.publicBundle)
        try hello.sign(with: keystore)
        await hub.handleFrame(try hello.encoded(), from: socket)
        _ = await hub.authedRoutingID(for: socket)
        _ = await socket.waitForFrames(3) // welcome + notify (+ nothing else)
        await TestSupport.wait(20)
        await socket.resetFrames()
        return socket
    }

    private func frames(_ socket: MockClientSocket) async -> [RelayFrame] {
        (await socket.frames).compactMap { try? RelayFrame.decode($0) }
    }

    private func error(_ socket: MockClientSocket) async throws -> RelayErrorNotice {
        for frame in await frames(socket) {
            if case let .error(notice) = frame { return notice }
        }
        throw MeshCoreError.invalidEnvelope("no error frame")
    }

    // MARK: Sender binding

    @Test func envelopeSenderMustMatchAuthenticatedIdentity() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        // Alice's socket sends an envelope signed by Mallory's key.
        let forged = try TestSupport.signedEnvelope(from: mallory, type: .msg, to: bob.publicBundle, body: Data("x".utf8))
        await services.hub.handleFrame(try forged.encoded(), from: aliceSocket)
        let notice = try await error(aliceSocket)
        #expect(notice.knownCode == .badSignature)
        #expect(notice.ref == forged.id)
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        #expect(await services.inbox.count(routingID: bobID) == 0)

        // And the same envelope from its real owner is accepted.
        let mallorySocket = try await auth(services.hub, mallory)
        await services.hub.handleFrame(try forged.encoded(), from: mallorySocket)
        #expect(await services.inbox.count(routingID: bobID) == 1)
    }

    // MARK: Byte / per-sender quotas and detailed errors

    @Test func byteQuotaRejectsAndDropOldestEvictsToMakeRoom() async throws {
        let dir = TestSupport.tempDir()
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let sample = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("payload".utf8))
        let encodedSize = Int64(try sample.encoded().count)

        let services = try makeServices(dir: dir) { config in
            config.maxInboxBytes = encodedSize + 5
            config.inboxEviction = .rejectNew
        }
        let socket = try await auth(services.hub, alice)
        await services.hub.handleFrame(try sample.encoded(), from: socket)
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 1)
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("second".utf8))
        await services.hub.handleFrame(try second.encoded(), from: socket)
        let notice = try await error(socket)
        #expect(notice.knownCode == .quota)
        #expect(notice.detail?.contains("byte") == true)

        // drop-oldest makes room instead of rejecting.
        let dir2 = TestSupport.tempDir()
        let evicting = try makeServices(dir: dir2) { config in
            config.maxInboxBytes = encodedSize + 5
            config.inboxEviction = .dropOldest
        }
        let socket2 = try await auth(evicting.hub, alice)
        await evicting.hub.handleFrame(try sample.encoded(), from: socket2)
        await evicting.hub.handleFrame(try second.encoded(), from: socket2)
        let remaining = await evicting.inbox.fetchAll(routingID: Fingerprint.routingID(for: bob.publicBundle)).map(\.id)
        #expect(remaining == [second.id])
    }

    @Test func perSenderQuotaStopsOneSenderFillingTheInbox() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir) { config in
            config.maxPerSenderUnacked = 1
        }
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8))
        await services.hub.handleFrame(try first.encoded(), from: aliceSocket)
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8))
        await services.hub.handleFrame(try second.encoded(), from: aliceSocket)
        let notice = try await error(aliceSocket)
        #expect(notice.knownCode == .quota)
        #expect(notice.detail?.contains("sender") == true)
        #expect(await services.inbox.count(routingID: bobID) == 1)

        let carolSocket = try await auth(services.hub, carol)
        let other = try TestSupport.signedEnvelope(from: carol, type: .msg, to: bob.publicBundle, body: Data("3".utf8))
        await services.hub.handleFrame(try other.encoded(), from: carolSocket)
        #expect(await services.inbox.count(routingID: bobID) == 2)
    }

    // MARK: Status tombstones + batch

    @Test func statusReportsQueuedAckedExpiredAndUnknownOnlyToSender() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceSocket = try await auth(services.hub, alice)
        let mallorySocket = try await auth(services.hub, mallory)
        let bobSocket = try await auth(services.hub, bob)

        let queued = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("q".utf8))
        await services.hub.handleFrame(try queued.encoded(), from: aliceSocket)
        await services.hub.handleFrame(try RelayFrame.status(RelayStatusRequest(ids: [queued.id, "missing"])).encoded(), from: aliceSocket)
        _ = await aliceSocket.waitForFrames(2)
        let queuedResults = try statusResults(await frames(aliceSocket))
        #expect(queuedResults.first(where: { $0.id == queued.id })?.state == .queued)
        #expect(queuedResults.first(where: { $0.id == queued.id })?.expiresAtMs != nil)
        #expect(queuedResults.first(where: { $0.id == "missing" })?.state == .unknown)

        // Another identity gets unknown for Alice's envelope.
        await services.hub.handleFrame(try RelayFrame.status(RelayStatusRequest(ids: [queued.id])).encoded(), from: mallorySocket)
        _ = await mallorySocket.waitForFrames(1)
        let other = try statusResults(await frames(mallorySocket))
        #expect(other.first?.state == .unknown)

        // Bob acks after fetch → tombstone says acked.
        _ = await services.inbox.fetchAll(routingID: Fingerprint.routingID(for: bob.publicBundle))
        await services.hub.handleFrame(try RelayFrame.ack(ids: [queued.id]).encoded(), from: bobSocket)
        await TestSupport.wait(20)
        await aliceSocket.resetFrames()
        await services.hub.handleFrame(try RelayFrame.status(RelayStatusRequest(ids: [queued.id])).encoded(), from: aliceSocket)
        _ = await aliceSocket.waitForFrames(1)
        let acked = try statusResults(await frames(aliceSocket))
        #expect(acked.first?.state == .acked)

        // An unacked envelope that expires reads as expired.
        let expiring = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("e".utf8))
        try await services.inbox.enqueue(routingID: Fingerprint.routingID(for: bob.publicBundle), envelope: expiring, maxInbox: 10, ttl: -10)
        await aliceSocket.resetFrames()
        await services.hub.handleFrame(try RelayFrame.status(RelayStatusRequest(ids: [expiring.id])).encoded(), from: aliceSocket)
        _ = await aliceSocket.waitForFrames(1)
        #expect(try statusResults(await frames(aliceSocket)).first?.state == .expired)
    }

    private func statusResults(_ frames: [RelayFrame]) throws -> [RelayStatusResult] {
        for frame in frames {
            if case let .statusResult(results) = frame { return results }
        }
        throw MeshCoreError.invalidEnvelope("no statusResult")
    }

    @Test func batchRoutesEachEnvelopeWithItsOwnConfirmation() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8))
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8))
        let batch = RelayFrame.batch([try first.encoded(), try second.encoded(), Data("garbage".utf8)])
        await services.hub.handleFrame(try batch.encoded(), from: socket)
        _ = await socket.waitForFrames(3)
        let decoded = await frames(socket)
        #expect(decoded.contains(.received(id: first.id)))
        #expect(decoded.contains(.received(id: second.id)))
        #expect(decoded.contains(where: {
            if case let .error(notice) = $0 { return notice.knownCode == .badEnvelope }
            return false
        }))
        #expect(await services.inbox.count(routingID: Fingerprint.routingID(for: bob.publicBundle)) == 2)
    }

    // MARK: Quarantine/allowlist gate

    @Test func unknownSenderGateQuarantinesOnlyUnlistedSendersAfterSync() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir) { config in
            config.unknownSenderPolicy = .quarantine
            config.requestMaxPerSender = 1
            config.requestMaxInbox = 2
        }
        let alice = SoftwareIdentityKeystore()
        let carol = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobSocket = try await auth(services.hub, bob)
        let aliceSocket = try await auth(services.hub, alice)
        let carolSocket = try await auth(services.hub, carol)
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)

        // Bob syncs an allowlist containing Alice only.
        await services.hub.handleFrame(try RelayFrame.allow(ids: [aliceID]).encoded(), from: bobSocket)
        await TestSupport.wait(20)
        let allowed = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("hi".utf8))
        await services.hub.handleFrame(try allowed.encoded(), from: aliceSocket)
        let summary1 = await services.inbox.adminSummary(routingID: bobID)
        #expect(summary1?.count == 1)
        #expect(summary1?.quarantined == 0)

        // Carol is not on the list → quarantined request bucket, cap 1 per sender.
        let request = try TestSupport.signedEnvelope(from: carol, type: .msg, to: bob.publicBundle, body: Data("request".utf8))
        await services.hub.handleFrame(try request.encoded(), from: carolSocket)
        let summary2 = await services.inbox.adminSummary(routingID: bobID)
        #expect(summary2?.count == 2)
        #expect(summary2?.quarantined == 1)
        let second = try TestSupport.signedEnvelope(from: carol, type: .msg, to: bob.publicBundle, body: Data("again".utf8))
        await services.hub.handleFrame(try second.encoded(), from: carolSocket)
        let notice = try await error(carolSocket)
        #expect(notice.knownCode == .quota)
        // Quarantine storage also gets the shorter request TTL.
        #expect((await services.inbox.adminSummary(routingID: bobID))?.count == 2)
    }

    // MARK: Push prefs / reports / shadow & temp bans

    @Test func pushPrefsSuppressMutedAlertsButNotVoIP() async throws {
        let dir = TestSupport.tempDir()
        let recorder = RecordingPushNotifier()
        let services = try makeServices(dir: dir, mutate: { config in
            config.pushCoalesceSeconds = 0
        }, push: recorder)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobSocket = try await auth(services.hub, bob)
        let aliceSocket = try await auth(services.hub, alice)
        await services.hub.handleFrame(
            try RelayFrame.pushPrefs(RelayPushPrefs(alertPush: true, mutedConversations: ["muted"])).encoded(),
            from: bobSocket
        )
        await TestSupport.wait(20)
        await services.hub.disconnect(socket: bobSocket)

        var muted = Envelope(type: .msg, to: bob.publicBundle.base64, conv: "muted", sender: alice.publicBundle.base64, body: Data("m".utf8))
        try muted.sign(with: alice)
        await services.hub.handleFrame(try muted.encoded(), from: aliceSocket)
        #expect(await recorder.routingIDs.isEmpty)

        var call = Envelope(type: .call, to: bob.publicBundle.base64, conv: "muted", sender: alice.publicBundle.base64, body: Data("c".utf8))
        try call.sign(with: alice)
        await services.hub.handleFrame(try call.encoded(), from: aliceSocket)
        #expect(await recorder.history.count == 1)
        #expect(await recorder.history.first?.kind == .voip)

        // Non-muted conversation still alerts.
        var other = Envelope(type: .msg, to: bob.publicBundle.base64, conv: "other", sender: alice.publicBundle.base64, body: Data("o".utf8))
        try other.sign(with: alice)
        await services.hub.handleFrame(try other.encoded(), from: aliceSocket)
        #expect(await recorder.history.contains(where: { $0.kind == .alert }))
    }

    @Test func reportsAreRecordedAndRateScopedToReporter() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let mallory = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let accused = Fingerprint.routingID(for: mallory.publicBundle)
        await services.hub.handleFrame(
            try RelayFrame.report(RelayReportRequest(accused: accused, messageIDs: ["m1", "m2"], reason: "spam")).encoded(),
            from: socket
        )
        _ = await socket.waitForFrames(1)
        let ack = await frames(socket).compactMap { frame -> String? in
            if case let .reportAck(id) = frame { return id }
            return nil
        }.first
        let id = try #require(ack)
        let list = try await services.reports.list()
        #expect(list.map(\.id) == [id])
        #expect(list.first?.accused == accused)
        #expect(list.first?.messageIDs == ["m1", "m2"])
        #expect(list.first?.status == "open")
    }

    @Test func shadowBanAcceptsAndDropsWithoutClosingTheSocket() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        let socket = try await auth(services.hub, alice)
        await services.blocklist.shadowBan(aliceID, reason: "abuse")
        let msg = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("x".utf8))
        await services.hub.handleFrame(try msg.encoded(), from: socket)
        _ = await socket.waitForFrames(1)
        #expect(await frames(socket).contains(.received(id: msg.id)))
        #expect(await services.inbox.count(routingID: bobID) == 0)
        #expect(await services.hub.authedRoutingID(for: socket) == aliceID)
    }

    @Test func temporaryBanLapsesByItself() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let id = Fingerprint.routingID(for: alice.publicBundle)
        await services.blocklist.ban(id, reason: "cooldown", until: Date().addingTimeInterval(60))
        #expect(await services.blocklist.isBanned(id, at: Date()))
        #expect(!(await services.blocklist.isBanned(id, at: Date().addingTimeInterval(120))))
        #expect(await services.blocklist.banned(at: Date().addingTimeInterval(120)).isEmpty)
    }

    // MARK: Drain and rotation

    @Test func drainClosesSessionsRefusesNewAcceptsAndFlipsReadiness() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let initialReady = await services.isReady()
        #expect(initialReady.ready)
        let closed = await services.hub.setDraining(true)
        #expect(closed == 1)
        #expect(await socket.isClosed)
        #expect(await socket.frames.contains(where: { data in
            if case let .error(notice) = (try? RelayFrame.decode(data)) ?? .ping {
                return notice.knownCode == .rate && notice.detail == "relay is draining"
            }
            return false
        }))

        let refused = MockClientSocket()
        await services.hub.accept(socket: refused)
        #expect(await refused.isClosed)
        #expect(await services.hub.authedRoutingID(for: refused) == nil)

        let ready = await services.isReady()
        #expect(!ready.ready)
        #expect(ready.reasons.contains("relay is draining"))

        _ = await services.hub.setDraining(false)
        let fresh = try await auth(services.hub, alice)
        #expect(await services.hub.authedRoutingID(for: fresh) != nil)
    }

    @Test func identityRotationPersistsAndPinnedChallengeFollowsChain() async throws {
        let dir = TestSupport.tempDir()
        let original = try RelayIdentity.loadMaterial(dataDir: dir, configuredKey: nil)
        let rotated = try RelayIdentity.rotate(dataDir: dir)
        #expect(rotated.rotationChain.count == 1)
        #expect(RelayRotation.verify(links: rotated.rotationChain, pinned: original.keystore.publicBundle, current: rotated.keystore.publicBundle))

        let reloaded = try RelayIdentity.loadMaterial(dataDir: dir, configuredKey: nil)
        #expect(reloaded.keystore.publicBundle == rotated.keystore.publicBundle)
        #expect(reloaded.rotationChain == rotated.rotationChain)

        let services = try makeServices(dir: dir)
        await services.hub.updateRelayIdentity(signer: rotated.keystore, rotationChain: rotated.rotationChain)
        let socket = MockClientSocket()
        await services.hub.accept(socket: socket)
        #expect(await socket.waitForFrames(1))
        let challenge = try Envelope.decode(await socket.frames[0])
        #expect(challenge.relayRotations == rotated.rotationChain)
        let verified = try RelayHandshake.verifyChallenge(
            challenge,
            expectedNonce: nil,
            pinned: original.keystore.publicBundle
        )
        #expect(verified == rotated.keystore.publicBundle)
    }


    // MARK: Quota overrides and adaptive shedding

    @Test func perIdentityQuotaOverrideAppliesToInboxAndDailyCap() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let aliceID = Fingerprint.routingID(for: alice.publicBundle)
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        try await services.quotas.put(QuotaOverrideRecord(
            routingID: bobID, maxInbox: 1, maxInboxBytes: 10_000_000, maxPerSenderUnacked: 10, dailyMessageLimit: nil
        ))
        try await services.quotas.put(QuotaOverrideRecord(
            routingID: aliceID, dailyMessageLimit: 1
        ))
        let aliceSocket = try await auth(services.hub, alice)
        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("1".utf8))
        await services.hub.handleFrame(try first.encoded(), from: aliceSocket)
        #expect(await services.inbox.count(routingID: bobID) == 1)
        // Second message hits Alice's daily-limit override = 1 first.
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("2".utf8))
        await services.hub.handleFrame(try second.encoded(), from: aliceSocket)
        let notice = try await error(aliceSocket)
        #expect(notice.knownCode == .rate)
        #expect(notice.detail?.contains("daily") == true)

        // Bob's inbox override = 1 rejects another sender at the inbox cap.
        try await services.quotas.put(QuotaOverrideRecord(routingID: aliceID, dailyMessageLimit: 100))
        let carol = SoftwareIdentityKeystore()
        let carolSocket = try await auth(services.hub, carol)
        let other = try TestSupport.signedEnvelope(from: carol, type: .msg, to: bob.publicBundle, body: Data("3".utf8))
        await services.hub.handleFrame(try other.encoded(), from: carolSocket)
        let quotaNotice = try await error(carolSocket)
        #expect(quotaNotice.knownCode == .quota)
        #expect(await services.inbox.count(routingID: bobID) == 1)
    }

    @Test func slowRouteActivatesTemporaryLoadShedding() async throws {
        let dir = TestSupport.tempDir()
        let services = try makeServices(dir: dir) { config in
            config.loadShedThresholdMilliseconds = 0.000001
            config.loadShedCooldownSeconds = 60
        }
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let socket = try await auth(services.hub, alice)
        let message = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("x".utf8))
        await services.hub.handleFrame(try message.encoded(), from: socket)
        #expect(await services.hub.shouldShed())
        let refused = MockClientSocket()
        await services.hub.accept(socket: refused)
        #expect(await refused.isClosed)
        #expect(await services.hub.authedRoutingID(for: refused) == nil)
        #expect(await services.metrics.value(.loadShedActivations) >= 1)
    }

    // MARK: Blob metadata / expiry

    @Test func blobStoresRecipientHashExpiryAndOneShot() async throws {
        let dir = TestSupport.tempDir()
        let store = try BlobStore(
            database: try RelayDatabase(path: dir.appendingPathComponent(RelayDatabase.fileName).path),
            dataDir: dir,
            oneShotGraceSeconds: 10
        )
        let id = UUID().uuidString.lowercased()
        let data = Data("ciphertext".utf8)
        let sha = Hashing.sha256Hex(data)
        try await store.put(
            id: id, data: data, maxBytes: 100, owner: "owner", recipient: "recipient",
            sha256: sha, expiresAt: Date().addingTimeInterval(60), oneShot: true
        )
        let record = try #require(await store.record(id: id))
        #expect(record.recipient == "recipient")
        #expect(record.sha256 == sha)
        #expect(record.oneShot)
        #expect(record.expiresAt != nil)
        #expect(try await store.get(id: id, ttlDays: 7) == data)
        // Per-blob expiry takes precedence over the longer relay TTL.
        let expired = await store.purge(before: Date().addingTimeInterval(-7 * 86_400), at: Date().addingTimeInterval(120))
        #expect(expired == 1)
    }
}
