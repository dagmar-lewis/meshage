import MeshCore
import CryptoKit
import SwiftUI

/// Attachment blob plumbing (PLAN §5/§7, M5 scope): client-side encryption with
/// a per-blob pairwise key, relay blob-store upload/download, local caching.
/// Blobs on relays are ciphertext; the blobID alone never decrypts anything.
@MainActor
final class BlobService: ObservableObject {
    private let store: ChatStore
    private let identity: any IdentityProviding
    /// Our home relay — where OUR attachments are fetched from. Uploads name
    /// the relay explicitly: a contact's blob goes to THEIR relay.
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

    init(store: ChatStore, identity: any IdentityProviding) {
        self.store = store
        self.identity = identity
    }

    /// Upload already-encrypted bytes to `relay`'s blob store. Encryption
    /// happens in the caller (`MessageService.sendAttachment`) under a fresh
    /// random content key that travels inside the sealed announcement — an
    /// attachment's secrecy then does not rest on the static pairwise secret.
    func upload(
        _ ciphertext: Data,
        blobID: String,
        relay: RelayClient,
        recipient: IdentityPublicBundle,
        ttlSeconds: Int? = nil,
        oneShot: Bool = false,
        progressKey: String? = nil
    ) async throws {
        let startedAt = Date()
        if let progressKey {
            uploadProgress[progressKey] = UploadProgress(sent: 0, total: Int64(ciphertext.count), startedAt: startedAt)
        }
        defer { if let progressKey { uploadProgress[progressKey] = nil } }

        try await relay.putBlob(
            id: blobID, data: ciphertext, recipient: recipient,
            ttlSeconds: ttlSeconds, oneShot: oneShot
        ) { sent, total in
            Task { @MainActor in
                // Keep the start time; send counters arrive on a session queue.
                let started = self.uploadProgress[progressKey ?? ""]?.startedAt ?? startedAt
                self.uploadProgress[progressKey ?? ""] = UploadProgress(sent: sent, total: total, startedAt: started)
            }
        }
    }

    /// Fetch, verify, decrypt, and cache an attachment. Returns the local file
    /// URL, or nil on failure (surface as a retryable placeholder in UI).
    func fetchAndStore(_ meta: AttachmentMeta, peer: IdentityPublicBundle?) async -> URL? {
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
            let plaintext = try BlobCrypto.decrypt(ciphertext, key: Self.contentKey(for: meta, identity: identity, peer: peer))

            try? FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plaintext.write(to: local, options: .atomic)
            // Recipient-confirmed deletion: the relay may drop the ciphertext
            // now instead of waiting for its fetch-grace timer. Best-effort;
            // old relays simply answer 404/405 and ignore it.
            try? await relay.ackBlob(id: meta.blobID)
            downloaded.insert(meta.blobID)
            return local
        } catch {
            failures.insert(meta.blobID)
            return nil
        }
    }

    /// The attachment's content key: the random one sealed inside the
    /// announcement when present, else the legacy derivation from the pairwise
    /// static secret (attachments sent before random keys existed).
    static func contentKey(for meta: AttachmentMeta, identity: any IdentityProviding, peer: IdentityPublicBundle?) throws -> SymmetricKey {
        if let key = meta.key.flatMap(BlobCrypto.contentKey(base64:)) {
            return key
        }
        guard let peer else {
            throw MeshCoreError.cryptoFailure("legacy attachment without a peer identity")
        }
        return try identity.agreementSource.blobKey(with: peer, blobID: meta.blobID)
    }

    /// Delete the cached plaintext of an attachment (message deleted).
    static func removeLocal(meta: AttachmentMeta) {
        try? FileManager.default.removeItem(at: localURL(for: meta.blobID))
    }

    /// A direct-link attachment was verified and decrypted: mark it present.
    func markDownloaded(_ blobID: String) {
        downloaded.insert(blobID)
        failures.remove(blobID)
    }

    func markFailed(_ blobID: String) {
        failures.insert(blobID)
    }

    static func localURL(for blobID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("attachments/\(blobID)")
    }
}
