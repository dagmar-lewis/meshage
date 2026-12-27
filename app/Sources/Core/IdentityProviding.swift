import MeshCore
import CryptoKit
import Foundation

/// What the messaging pipeline needs from the device identity. `IdentityManager`
/// is the production implementation (Secure Enclave / SecKey signing); tests
/// supply a software-keys stand-in so two full `MessageService`s can talk to
/// each other and to a real relay hub in-process.
@MainActor
protocol IdentityProviding: AnyObject {
    var bundle: IdentityPublicBundle { get }
    var keystore: any IdentityKeystore { get }
    var agreementSource: AgreementKeySource { get }
    /// Hex routing ID (fingerprint) — stable identity key.
    var routingID: String { get }
    /// Display name this device puts in notification previews.
    var alias: String { get }
    /// Short profile bio shared with contacts (empty = none).
    var bio: String { get }
    /// Session for a direction (PLAN §6): `context` is the sender's routing ID,
    /// so both peers derive identical per-direction chains.
    func session(with peer: IdentityPublicBundle, context: String) throws -> PairwiseSession
}

extension IdentityManager: IdentityProviding {}

/// Software-keys identity (plain P-256 pairs) — the test stand-in for
/// `IdentityManager`, and the shape any future software fallback would take.
@MainActor
final class SoftwareIdentity: IdentityProviding {
    let bundle: IdentityPublicBundle
    let keystore: any IdentityKeystore
    let agreementSource: AgreementKeySource
    var alias: String
    var bio: String

    init(alias: String = "", bio: String = "") {
        self.alias = alias
        self.bio = bio
        let signing = P256.Signing.PrivateKey()
        let agreement = P256.KeyAgreement.PrivateKey()
        bundle = IdentityPublicBundle(signing: signing.publicKey, agreement: agreement.publicKey)
        keystore = SoftwareIdentityKeystore(signing: signing, agreement: agreement)
        agreementSource = SoftwareAgreementKey(agreement)
    }

    var routingID: String { Fingerprint.routingID(for: bundle) }

    func session(with peer: IdentityPublicBundle, context: String) throws -> PairwiseSession {
        try agreementSource.makeSession(with: peer, context: context)
    }

    /// The card this identity would hand to a contact.
    func contactCard(alias: String, relayURL: String?, bio: String? = nil) -> ContactCard {
        ContactCard(pub: bundle.base64, alias: alias, relay: relayURL, endpoints: [], tailscaleInvite: nil, bio: bio)
    }
}
