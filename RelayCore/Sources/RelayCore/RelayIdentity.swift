import Crypto
import Foundation
import MeshCore

public enum RelayIdentityError: Error, Equatable {
    /// `RELAY_IDENTITY_KEY` is not a base64 raw P-256 private key.
    case malformedKey
    /// The generated key could not be persisted in the data directory.
    case notWritable
    /// Rotation needs the file-backed identity; `RELAY_IDENTITY_KEY` is fixed
    /// by the operator's environment and cannot be rotated from the relay.
    case rotationUnavailable
}

/// The relay's signing identity plus its rotation proof chain.
public struct RelayIdentityMaterial: Sendable {
    public let keystore: SoftwareIdentityKeystore
    public let rotationChain: [RelayRotationLink]

    public init(keystore: SoftwareIdentityKeystore, rotationChain: [RelayRotationLink] = []) {
        self.keystore = keystore
        self.rotationChain = rotationChain
    }
}

/// The relay's handshake identity (PLAN.md §1: "relay identity key signed into
/// protocol handshake"). The relay signs its challenge with a P-256 key, so a
/// client can pin it on first contact and keep authenticating the relay even
/// over a plain `ws://` connection where TLS provides no assurance.
///
/// The key comes from `RELAY_IDENTITY_KEY` (base64 raw private key) or is
/// generated once and persisted as `<dataDir>/relay-identity.json` with
/// owner-only permissions. A deliberate rotation (`rotate`) creates a successor
/// key and appends a `RelayRotationLink` signed by the old key; pinned clients
/// receive the chain in the challenge and move their pin instead of halting.
public enum RelayIdentity {
    struct Stored: Codable {
        var signing: String
        var agreement: String
        /// Links ordered oldest -> newest: each link's sender is the bundle
        /// before that step; the current bundle follows the last link.
        var rotationChain: [RelayRotationLink]?
    }

    public static let fileName = "relay-identity.json"
    /// Keep a bounded tail of the chain (enough for clients offline through
    /// many rotations without letting the file grow unbounded).
    static let maxRotationLinks = 16

    /// Load or create the relay's signing keystore (legacy helper).
    public static func load(dataDir: URL, configuredKey: String?) throws -> SoftwareIdentityKeystore {
        try loadMaterial(dataDir: dataDir, configuredKey: configuredKey).keystore
    }

    /// Load or create the signing identity and its rotation chain.
    public static func loadMaterial(dataDir: URL, configuredKey: String?) throws -> RelayIdentityMaterial {
        if let configuredKey {
            guard let raw = Data(base64Encoded: configuredKey), let signing = try? P256.Signing.PrivateKey(rawRepresentation: raw) else {
                throw RelayIdentityError.malformedKey
            }
            // Only the signing half is used on the wire; the agreement key
            // exists because a bundle carries both.
            return RelayIdentityMaterial(keystore: SoftwareIdentityKeystore(signing: signing, agreement: P256.KeyAgreement.PrivateKey()))
        }

        let file = dataDir.appendingPathComponent(fileName)
        if let data = FileManager.default.contents(atPath: file.path),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           let signingRaw = Data(base64Encoded: stored.signing),
           let agreementRaw = Data(base64Encoded: stored.agreement),
           let signing = try? P256.Signing.PrivateKey(rawRepresentation: signingRaw),
           let agreement = try? P256.KeyAgreement.PrivateKey(rawRepresentation: agreementRaw) {
            return RelayIdentityMaterial(
                keystore: SoftwareIdentityKeystore(signing: signing, agreement: agreement),
                rotationChain: stored.rotationChain ?? []
            )
        }

        let signing = P256.Signing.PrivateKey()
        let agreement = P256.KeyAgreement.PrivateKey()
        let keystore = SoftwareIdentityKeystore(signing: signing, agreement: agreement)
        try persist(dataDir: dataDir, keystore: keystore, chain: [])
        return RelayIdentityMaterial(keystore: keystore, rotationChain: [])
    }

    /// Generate a successor identity, append a proof signed by the current key
    /// to its chain, persisted atomically (0600). The old signing key is no
    /// longer stored; existing clients pinned to it can follow the chain.
    public static func rotate(dataDir: URL) throws -> RelayIdentityMaterial {
        let old = try loadMaterial(dataDir: dataDir, configuredKey: nil)
        let newSigning = P256.Signing.PrivateKey()
        let newAgreement = P256.KeyAgreement.PrivateKey()
        let newKeystore = SoftwareIdentityKeystore(signing: newSigning, agreement: newAgreement)
        let link = try RelayRotation.link(from: old.keystore, to: newKeystore.publicBundle)
        let chain = Array((old.rotationChain + [link]).suffix(maxRotationLinks))
        try persist(dataDir: dataDir, keystore: newKeystore, chain: chain)
        return RelayIdentityMaterial(keystore: newKeystore, rotationChain: chain)
    }

    private static func persist(dataDir: URL, keystore: SoftwareIdentityKeystore, chain: [RelayRotationLink]) throws {
        let stored = Stored(
            signing: keystore.signingKeyRawRepresentation.base64EncodedString(),
            agreement: keystore.agreementKeyRawRepresentation.base64EncodedString(),
            rotationChain: chain.isEmpty ? nil : chain
        )
        do {
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let file = dataDir.appendingPathComponent(fileName)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(stored).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            throw RelayIdentityError.notWritable
        }
    }
}
