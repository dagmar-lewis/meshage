import MeshCore
import CryptoKit
import SwiftUI

/// Attachment blob plumbing (PLAN §5/§7, M5 scope): client-side encryption with
/// a per-blob pairwise key, relay blob-store upload/download, local caching.
/// Blobs on relays are ciphertext; the blobID alone never decrypts anything.
@MainActor
final class BlobService: ObservableObject {
    private let store: ChatStore
    private let identity: IdentityManager
    /// Set by MessageService when the relay client is (re)created.
    weak var relay: RelayClient?

    /// Blob IDs fetched and stored locally (drives bubble UI refresh).
    @Published private(set) var downloaded: Set<String> = []
    @Published private(set) var failures: Set<String> = []
    /// Live upload progress keyed by placeholder message id (M6-UX): drives
    /// the percent + speed counter on the outgoing attachment bubble.
    @Published private(set) var uploadProgress: [String: UploadProgress] = [:]

    struct UploadProgress: Equatable {
        let sent: Int64
        let total: Int64
        let startedAt: Date
    }

    init(store: ChatStore, identity: IdentityManager) {
        self.store = store
        self.identity = identity
    }

    /// Encrypt + upload to the relay blob store.
    func upload(_ data: Data, blobID: String, peer: IdentityPublicBundle, progressKey: String? = nil) async throws {
        guard let relay else { throw MeshCoreError.transportClosed }
        let key = try identity.agreementSource.blobKey(with: peer, blobID: blobID)
        let ciphertext = try BlobCrypto.encrypt(data, key: key)

        let startedAt = Date()
        if let progressKey {
            uploadProgress[progressKey] = UploadProgress(sent: 0, total: Int64(ciphertext.count), startedAt: startedAt)
        }
        defer { if let progressKey { uploadProgress[progressKey] = nil } }

        try await relay.putBlob(id: blobID, data: ciphertext) { sent, total in
            Task { @MainActor in
                // Keep the start time; send counters arrive on a session queue.
                let started = self.uploadProgress[progressKey ?? ""]?.startedAt ?? startedAt
                self.uploadProgress[progressKey ?? ""] = UploadProgress(sent: sent, total: total, startedAt: started)
            }
        }
    }

    /// Fetch, verify, decrypt, and cache an attachment. Returns the local file
    /// URL, or nil on failure (surface as a retryable placeholder in UI).
    func fetchAndStore(_ meta: AttachmentMeta, peer: IdentityPublicBundle) async -> URL? {
        let local = Self.localURL(for: meta.blobID)
        if FileManager.default.fileExists(atPath: local.path) {
            downloaded.insert(meta.blobID)
            return local
        }
        guard let relay else { return nil }
        do {
            let ciphertext = try await relay.getBlob(id: meta.blobID)
            // Verify against the announced ciphertext hash before decrypting.
            let hex = Data(SHA256.hash(data: ciphertext)).hexString
            guard hex == meta.sha256.lowercased() else {
                throw MeshCoreError.cryptoFailure("blob hash mismatch")
            }
            let key = try identity.agreementSource.blobKey(with: peer, blobID: meta.blobID)
            let plaintext = try BlobCrypto.decrypt(ciphertext, key: key)

            try? FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plaintext.write(to: local, options: .atomic)
            downloaded.insert(meta.blobID)
            return local
        } catch {
            failures.insert(meta.blobID)
            return nil
        }
    }

    static func localURL(for blobID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("attachments/\(blobID)")
    }
}
