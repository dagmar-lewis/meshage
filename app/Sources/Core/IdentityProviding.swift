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

    // MARK: Linked devices (multi-device)

    /// The account (primary) identity bundle. Equals `bundle` on the primary
    /// device; on a linked device this is the primary's bundle.
    var accountBundle: IdentityPublicBundle { get }
    /// Hex routing ID of the account (primary) identity — the identity
    /// contacts know and conversations are keyed by.
    var accountRoutingID: String { get }
    /// True when this device is a delegated companion device.
    var isLinkedDevice: Bool { get }
    /// The primary-signed delegation authorizing this device (nil on primary).
    var ownDelegation: DeviceDelegation? { get }
    /// Become a delegated companion of `primaryBundle` (after the primary's
    /// `device-link` welcome). Sets alias/bio (marks the app onboarded).
    func installLinkedAccount(primaryBundle: IdentityPublicBundle, delegation: DeviceDelegation, alias: String, bio: String)
    /// Forget the linked-account binding and replace this device's keys with a
    /// fresh identity (returns the app to onboarding).
    func resetLinkedAccount() async
}

extension IdentityProviding {
    var accountBundle: IdentityPublicBundle { bundle }
    var accountRoutingID: String { routingID }
    var isLinkedDevice: Bool { false }
    var ownDelegation: DeviceDelegation? { nil }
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
    private var linkedPrimary: IdentityPublicBundle?
    private var linkedDelegation: DeviceDelegation?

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

    var accountBundle: IdentityPublicBundle { linkedPrimary ?? bundle }
    var accountRoutingID: String { Fingerprint.routingID(for: accountBundle) }
    var isLinkedDevice: Bool { linkedPrimary != nil }
    var ownDelegation: DeviceDelegation? { linkedDelegation }

    func installLinkedAccount(primaryBundle: IdentityPublicBundle, delegation: DeviceDelegation, alias: String, bio: String) {
        guard delegation.verify(),
              delegation.device == bundle.base64,
              delegation.primary == primaryBundle.base64 else { return }
        linkedPrimary = primaryBundle
        linkedDelegation = delegation
        self.alias = alias
        self.bio = bio
    }

    func resetLinkedAccount() async {
        linkedPrimary = nil
        linkedDelegation = nil
        alias = ""
        bio = ""
    }

    func session(with peer: IdentityPublicBundle, context: String) throws -> PairwiseSession {
        try agreementSource.makeSession(with: peer, context: context)
    }

    /// The card this identity would hand to a contact.
    func contactCard(alias: String, relayURL: String?, bio: String? = nil) -> ContactCard {
        ContactCard(pub: bundle.base64, alias: alias, relay: relayURL, endpoints: [], tailscaleInvite: nil, bio: bio)
    }
}
