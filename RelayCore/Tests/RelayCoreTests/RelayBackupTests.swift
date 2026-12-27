import Crypto
import Foundation
import MeshCore
import Testing
@testable import RelayCore

/// Online backup snapshot (SQLite backup API), checksum manifest and verified
/// restore into a clean data directory.
@Suite struct RelayBackupTests {
    @Test func onlineBackupRestoresDatabaseBlobsAndIdentity() async throws {
        let sourceDir = TestSupport.tempDir()
        let services = try TestSupport.makeServices(dataDir: sourceDir, signedChallenge: true)
        let alice = SoftwareIdentityKeystore()
        let bob = SoftwareIdentityKeystore()
        let bobID = Fingerprint.routingID(for: bob.publicBundle)
        let first = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("one".utf8))
        try await services.inbox.enqueue(routingID: bobID, envelope: first, maxInbox: 10)

        let blobID = UUID().uuidString.lowercased()
        let blobBytes = Data("ciphertext-blob".utf8)
        try await services.blobs.put(
            id: blobID, data: blobBytes, maxBytes: 1024, owner: Fingerprint.routingID(for: alice.publicBundle),
            recipient: bobID, sha256: Hashing.sha256Hex(blobBytes)
        )

        let backupDir = TestSupport.tempDir().appendingPathComponent("snapshot")
        try RelayBackup.backup(dataDir: sourceDir, to: backupDir)

        // Mutate after the snapshot: the restore must reflect the snapshot,
        // not later writes.
        let second = try TestSupport.signedEnvelope(from: alice, type: .msg, to: bob.publicBundle, body: Data("two".utf8))
        try await services.inbox.enqueue(routingID: bobID, envelope: second, maxInbox: 10)

        let manifest = try RelayBackup.verify(backupDir: backupDir)
        #expect(manifest.schemaVersion == RelayDatabase.schemaVersion)
        let paths = Set(manifest.files.map(\.path))
        #expect(paths.contains("relay.db"))
        #expect(paths.contains("blobs/\(blobID).blob"))
        #expect(paths.contains(RelayIdentity.fileName))

        let restoredDir = TestSupport.tempDir().appendingPathComponent("restored")
        let restoredManifest = try RelayBackup.restore(from: backupDir, to: restoredDir)
        #expect(restoredManifest.files.count == manifest.files.count)

        let restored = try TestSupport.makeServices(dataDir: restoredDir, signedChallenge: true)
        let queued = await restored.inbox.fetchAll(routingID: bobID)
        #expect(queued.map(\.id) == [first.id])
        #expect(try await restored.blobs.get(id: blobID, ttlDays: 7) == blobBytes)
        let restoredIdentity = try RelayIdentity.loadMaterial(dataDir: restoredDir, configuredKey: nil)
        #expect(restoredIdentity.keystore.publicBundle == services.identity?.publicBundle)
        #expect(restoredIdentity.rotationChain == services.rotationChain)
    }

    @Test func backupRefusesNonEmptyDestinationAndRestoreRefusesOverwrite() async throws {
        let sourceDir = TestSupport.tempDir()
        _ = try TestSupport.makeServices(dataDir: sourceDir)
        let backupDir = TestSupport.tempDir().appendingPathComponent("snap")
        try RelayBackup.backup(dataDir: sourceDir, to: backupDir)
        #expect(throws: RelayBackupError.self) {
            try RelayBackup.backup(dataDir: sourceDir, to: backupDir)
        }
        // Restoring over the live source dir needs --force.
        #expect(throws: RelayBackupError.self) {
            try RelayBackup.restore(from: backupDir, to: sourceDir, force: false)
        }
        _ = try RelayBackup.restore(from: backupDir, to: sourceDir, force: true)
    }

    @Test func tamperedBackupFailsVerification() async throws {
        let sourceDir = TestSupport.tempDir()
        _ = try TestSupport.makeServices(dataDir: sourceDir)
        let backupDir = TestSupport.tempDir().appendingPathComponent("snap")
        try RelayBackup.backup(dataDir: sourceDir, to: backupDir)
        let target = backupDir.appendingPathComponent("relay.db")
        var data = try Data(contentsOf: target)
        data.append(contentsOf: [0, 0, 0])
        try data.write(to: target)
        #expect(throws: RelayBackupError.self) {
            try RelayBackup.verify(backupDir: backupDir)
        }
    }
}
