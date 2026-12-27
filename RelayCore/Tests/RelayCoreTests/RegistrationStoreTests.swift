import Crypto
import Foundation
import MeshCore
import Testing
@testable import RelayCore

/// Signed registration records + per-identity daily message caps
/// (PLAN §7/§12). Deterministic via injected `at:` dates.
@Suite struct RegistrationStoreTests {
    private let dir = TestSupport.tempDir()

    private func makeStore() throws -> RegistrationStore {
        try RegistrationStore(dataDir: dir)
    }

    @Test func registerPersistsAndSurvivesRestart() async throws {
        let keystore = SoftwareIdentityKeystore()
        let routingID = Fingerprint.routingID(for: keystore.publicBundle)
        let store = try makeStore()
        let returned = try await store.register(keystore.publicBundle)
        #expect(returned == routingID)
        #expect(await store.isRegistered(routingID))

        let reloaded = try makeStore()
        #expect(await reloaded.isRegistered(routingID))
    }

    @Test func malformedBundleIsRejected() async throws {
        // A bundle whose signing key cannot produce a fingerprint (garbage
        // point bytes) yields an empty routing ID — registration must refuse.
        let store = try makeStore()
        let bogus = IdentityPublicBundle(signing: Data(repeating: 0, count: 65), agreement: Data(repeating: 0, count: 65))
        do {
            _ = try await store.register(bogus)
            Issue.record("expected invalidRoutingID")
        } catch RegistrationError.invalidRoutingID {
            // expected
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func dailyCapEnforcedAndResetByUTCDate() async throws {
        let keystore = SoftwareIdentityKeystore()
        let routingID = try await makeStore().register(keystore.publicBundle)
        let store = try makeStore()

        var day = Date(timeIntervalSince1970: 1_760_000_000) // some UTC day
        #expect(await store.recordMessage(routingID, dailyLimit: 2, at: day))
        #expect(await store.recordMessage(routingID, dailyLimit: 2, at: day.addingTimeInterval(60)))
        #expect(!(await store.recordMessage(routingID, dailyLimit: 2, at: day.addingTimeInterval(120))))

        // Next UTC day: counter resets.
        day = day.addingTimeInterval(86_400)
        #expect(await store.recordMessage(routingID, dailyLimit: 2, at: day))
    }

    @Test func unregisteredIdentityCannotSend() async throws {
        let store = try makeStore()
        #expect(!(await store.recordMessage("\(String(repeating: "0", count: 63))1", dailyLimit: 100)))
    }

    @Test func reRegistrationKeepsCountersAndRefreshesBundle() async throws {
        let signing = P256.Signing.PrivateKey()
        let keystore = SoftwareIdentityKeystore(
            signing: signing,
            agreement: P256.KeyAgreement.PrivateKey()
        )
        let store = try makeStore()
        let routingID = try await store.register(keystore.publicBundle)
        #expect(await store.recordMessage(routingID, dailyLimit: 10))

        // Same signing key, new agreement key → same routing ID, counters kept.
        let rotated = SoftwareIdentityKeystore(signing: signing, agreement: P256.KeyAgreement.PrivateKey())
        #expect(Fingerprint.routingID(for: rotated.publicBundle) == routingID)
        _ = try await store.register(rotated.publicBundle)
        let record = await store.record(routingID)
        #expect(record?.dailyMessageCount == 1)
        #expect(record?.pub == rotated.publicBundle.base64)
    }

    @Test func flushedCountersSurviveARestart() async throws {
        let keystore = SoftwareIdentityKeystore()
        let routingID = try await makeStore().register(keystore.publicBundle)
        let first = try makeStore()
        let day = Date(timeIntervalSince1970: 1_760_000_000)
        #expect(await first.recordMessage(routingID, dailyLimit: 3, at: day))
        #expect(await first.recordMessage(routingID, dailyLimit: 3, at: day))
        await first.flushCounters(at: day)

        // A restarted relay resumes from the persisted count, so a restart
        // cannot be used to reset the daily cap.
        let second = try makeStore()
        #expect(await second.recordMessage(routingID, dailyLimit: 3, at: day))
        #expect(!(await second.recordMessage(routingID, dailyLimit: 3, at: day)))
    }

    @Test func forgetRemovesARegistration() async throws {
        let keystore = SoftwareIdentityKeystore()
        let routingID = Fingerprint.routingID(for: keystore.publicBundle)
        let store = try makeStore()
        _ = try await store.register(keystore.publicBundle)
        #expect(await store.isRegistered(routingID))

        #expect(await store.forget(routingID))
        #expect(!(await store.isRegistered(routingID)))
        #expect(!(await store.recordMessage(routingID, dailyLimit: 10)))
        #expect(await store.forget(routingID) == false)
    }
}
