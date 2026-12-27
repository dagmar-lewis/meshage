import MeshCore
import CryptoKit
import Foundation
import OSLog
import Security

/// Owns the device identity (PLAN §2): one P-256 signing key + one agreement key.
///
/// Split rationale:
/// - **Signing key** is a `SecKey` (Security.framework) so it pairs into a
///   keychain `SecIdentity` — the self-signed TLS cert whose key IS the identity
///   key — and signs envelopes. Enclave-backed (`kSecAttrTokenID`) on device.
/// - **Agreement key** is a CryptoKit key because iOS exposes ECDH only through
///   CryptoKit; its raw shared secrets feed `PairwiseSession` (hash ratchet).
/// - Enclave keys are non-exportable → losing the device loses the identity
///   (PLAN risk #4; v1 has no backup — open decision, §13).
/// - Simulator / enclave-less: software keys, same code paths.
@MainActor
final class IdentityManager: ObservableObject {
    static let shared = IdentityManager()

    /// The concrete SecKey-backed keystore (the TLS cert needs its `SecKey`).
    private(set) var secKeyKeystore: SecKeyKeystore
    /// The protocol's view of the same keystore (exact type match for
    /// `IdentityProviding`; a concrete-typed property cannot witness it).
    var keystore: any IdentityKeystore { secKeyKeystore }
    private(set) var agreementSource: AgreementKeySource
    private(set) var usesSecureEnclave: Bool
    private(set) var tlsIdentity: SecIdentity?

    /// Derived from the live keystore, not stored: `createIdentity` replaces
    /// the keys at onboarding, and the pre-onboarding placeholder's bundle must
    /// not outlive them (cards and envelope `sender` fields read this).
    var bundle: IdentityPublicBundle { keystore.publicBundle }
    var fingerprint: Data { bundle.fingerprint ?? Data() }
    var displayFingerprint: String { bundle.displayFingerprint }
    var routingID: String { Fingerprint.routingID(for: bundle) }

    @Published var alias: String {
        didSet { UserDefaults.standard.set(alias, forKey: "identity.alias") }
    }

    /// Short profile bio shown on the contact card / shared via profile
    /// updates (≤140 chars). Local until published; never secret.
    @Published var bio: String {
        didSet { UserDefaults.standard.set(bio, forKey: "identity.bio") }
    }

    private init() {
        let material = Self.loadOrCreate()
        secKeyKeystore = material.keystore
        agreementSource = material.agreementSource
        usesSecureEnclave = material.usesSecureEnclave
        alias = UserDefaults.standard.string(forKey: "identity.alias") ?? ""
        bio = UserDefaults.standard.string(forKey: "identity.bio") ?? ""
        Self.publishPreviewKey(secureEnclave: material.usesSecureEnclave, persist: material.agreementPersist)
    }

    var isOnboarded: Bool { !alias.isEmpty }

    /// Set by the composition root: called with the successor's bundle right
    /// before a NEW identity replaces the current one, so contacts can be
    /// told who moved (identity handoff, PLAN §2). On first onboarding there
    /// is no predecessor and the hook is not called.
    @MainActor var willSwitchIdentity: ((IdentityPublicBundle) -> Void)?

    /// Generate everything a new identity needs WITHOUT installing it: the
    /// handoff flow announces this bundle from the old identity first.
    func prepareIdentity() async throws -> (material: GeneratedMaterial, bundle: IdentityPublicBundle) {
        let material = try await Task.detached(priority: .userInitiated) {
            try Self.generateKeyMaterial()
        }.value
        let bundle = try KeyMaterial.publicBundle(
            signingKey: material.signingKey,
            agreementKey: material.agreement.publicKey
        )
        return (material, bundle)
    }

    /// Install a prepared identity (after the handoff was announced).
    func installIdentity(_ material: GeneratedMaterial, alias: String) {
        secKeyKeystore = SecKeyKeystore(
            signingKey: material.signingKey,
            publicBundle: try! KeyMaterial.publicBundle(
                signingKey: material.signingKey,
                agreementKey: material.agreement.publicKey
            ),
            agreementSource: material.agreement.source
        )
        agreementSource = material.agreement.source
        usesSecureEnclave = material.usesSecureEnclave
        self.alias = alias
        tlsIdentity = nil // the old cert was built over the old key
        Self.publishPreviewKey(secureEnclave: material.usesSecureEnclave, persist: material.agreement.persist)
        try? Keychain.save(account: "agreement.key", data: material.agreement.persist)
        UserDefaults.standard.set(material.usesSecureEnclave, forKey: "identity.usesSE")
        Task { [weak self] in _ = await self?.ensureTLSIdentity() }
    }

    /// Enclave keys on device. The simulator *emulates* the Secure Enclave
    /// (`setoken`), but those keys are non-exportable, which breaks the TLS
    /// identity path (no cert↔key identity can be built) — simulator runs use
    /// software keys so the listener gets a certificate.
    private nonisolated static var secureEnclaveSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return SecureEnclave.isAvailable
        #endif
    }

    /// Key-generation material produced off the main actor (see createIdentity).
    struct GeneratedMaterial {
        let signingKey: SecKey
        let agreement: KeyMaterial.GeneratedAgreement
        let usesSecureEnclave: Bool
    }

    /// Hardware-bound key generation (Secure Enclave on device) — runs on a
    /// background task. Nonisolated by design: it touches no actor state.
    private nonisolated static func generateKeyMaterial() throws -> GeneratedMaterial {
        let wantsSE = secureEnclaveSupported
        var signingKey = try? KeyMaterial.generateSigningKey(secureEnclave: wantsSE)
        var agreement = try? KeyMaterial.generateAgreementKey(secureEnclave: wantsSE)
        var usesSE = wantsSE && signingKey != nil && agreement != nil

        if signingKey == nil || agreement == nil {
            // Enclave unavailable/failed — software fallback.
            signingKey = try? KeyMaterial.generateSigningKey(secureEnclave: false)
            agreement = try? KeyMaterial.generateAgreementKey(secureEnclave: false)
            usesSE = false
        }
        guard let sk = signingKey, let ag = agreement else {
            throw MeshCoreError.cryptoFailure("identity generation failed")
        }
        return GeneratedMaterial(signingKey: sk, agreement: ag, usesSecureEnclave: usesSE)
    }

    /// Fresh identity at onboarding time. Key generation is hardware-bound
    /// (Secure Enclave round-trips on device) and runs OFF the main actor —
    /// synchronously blocking the UI here froze onboarding for seconds on
    /// device (the "Create identity" spinner hung mid-animation).
    func createIdentity(alias: String) async throws {
        Logger(subsystem: "app.meshage", category: "identity").info("creating identity")
        let prepared = try await prepareIdentity()
        // Replacing an existing identity (not first onboarding): contacts are
        // told who the successor is, from the old identity, before the switch.
        if isOnboarded {
            willSwitchIdentity?(prepared.bundle)
        }
        installIdentity(prepared.material, alias: alias)
        Logger(subsystem: "app.meshage", category: "identity").info("identity created")
    }

    /// TLS identity (cert + key link) for the direct listener. Built once.
    func ensureTLSIdentity() async -> SecIdentity? {
        if let tlsIdentity { return tlsIdentity }
        let key = secKeyKeystore.signingKey
        do {
            let fingerprintPrefix = displayFingerprint.replacingOccurrences(of: " ", with: "")
            let certDER = try CertificateBuilder.selfSignedCert(
                privateKey: key,
                commonName: "meshage-\(String(fingerprintPrefix.prefix(8)))"
            )
            let identity = try CertificateBuilder.makeIdentity(
                certDER: certDER,
                privateKey: key
            )
            tlsIdentity = identity
            return identity
        } catch {
            // A nil identity means the direct listener starts without TLS
            // credentials (every handshake fails) — never keep that silent.
            Logger(subsystem: "app.meshage", category: "identity")
                .error("TLS identity unavailable (\(String(describing: error), privacy: .public)) — direct listener will have no certificate")
            return nil
        }
    }

    /// Sign an envelope in place.
    func sign(_ envelope: inout Envelope) throws {
        try envelope.sign(with: secKeyKeystore)
    }

    /// Contact card from current identity + settings.
    func contactCard(endpoints: [Endpoint], relayURL: String?, tailscaleInvite: String?, relayURLs: [String] = []) -> ContactCard {
        let trimmedBio = bio.trimmingCharacters(in: .whitespacesAndNewlines)
        var ordered: [String] = []
        for url in ([relayURL].compactMap { $0 } + relayURLs) where !ordered.contains(url) {
            ordered.append(url)
        }
        return ContactCard(
            pub: accountBundle.base64,
            alias: alias.isEmpty ? "Anonymous" : alias,
            relay: relayURL ?? ordered.first,
            endpoints: endpoints,
            tailscaleInvite: tailscaleInvite,
            bio: trimmedBio.isEmpty ? nil : String(trimmedBio.prefix(140)),
            relays: ordered.count > 1 ? ordered : nil
        )
    }

    /// Session for a direction (PLAN §6): `context` is the sender's routing ID,
    /// so both peers derive identical per-direction chains.
    func session(with peer: IdentityPublicBundle, context senderRoutingID: String) throws -> PairwiseSession {
        try agreementSource.makeSession(with: peer, context: senderRoutingID)
    }

    // MARK: Linked devices (multi-device)

    /// UserDefaults keys holding the linked-account binding on a companion
    /// device. Absent on the primary device (account == this device).
    static let primaryBundleKey = "account.primaryBundle"
    static let delegationKey = "account.delegation"

    var isLinkedDevice: Bool {
        UserDefaults.standard.string(forKey: Self.primaryBundleKey) != nil
    }

    var accountBundle: IdentityPublicBundle {
        if let raw = UserDefaults.standard.string(forKey: Self.primaryBundleKey),
           let primary = IdentityPublicBundle(base64: raw) {
            return primary
        }
        return bundle
    }

    var accountRoutingID: String {
        Fingerprint.routingID(for: accountBundle)
    }

    var ownDelegation: DeviceDelegation? {
        guard let raw = UserDefaults.standard.string(forKey: Self.delegationKey),
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DeviceDelegation.self, from: data)
    }

    func installLinkedAccount(primaryBundle: IdentityPublicBundle, delegation: DeviceDelegation, alias: String, bio: String) {
        installWelcome(primaryBundle: primaryBundle, delegation: delegation, alias: alias, bio: bio)
    }

    func resetLinkedAccount() async {
        await resetToFreshIdentity()
    }

    /// Install the account state a primary sent in its `device-link` welcome:
    /// this device keeps its own keys and becomes a delegated companion of
    /// `primaryBundle`. Sets alias/bio (which marks the app onboarded).
    func installWelcome(primaryBundle: IdentityPublicBundle, delegation: DeviceDelegation, alias: String, bio: String) {
        guard delegation.verify(),
              delegation.device == bundle.base64,
              delegation.primary == primaryBundle.base64 else {
            return
        }
        UserDefaults.standard.set(primaryBundle.base64, forKey: Self.primaryBundleKey)
        if let data = try? JSONEncoder().encode(delegation), let raw = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(raw, forKey: Self.delegationKey)
        }
        self.bio = bio
        self.alias = alias
    }

    /// Remove the linked-account binding and replace this device's keys with a
    /// fresh identity, returning the app to onboarding. Used by "Unlink this
    /// device" (the primary keeps the account; contacts still have it).
    func resetToFreshIdentity() async {
        UserDefaults.standard.removeObject(forKey: Self.primaryBundleKey)
        UserDefaults.standard.removeObject(forKey: Self.delegationKey)
        if let prepared = try? await prepareIdentity() {
            installIdentity(prepared.material, alias: "")
        }
        bio = ""
        alias = ""
    }

    // MARK: Load / restore

    /// Hand the agreement key's persisted form to the shared preview store so
    /// the Notification Service Extension can open sealed previews
    /// (`PreviewKeyStore` has the sharing channels and their limits).
    private static func publishPreviewKey(secureEnclave: Bool, persist: Data) {
        PreviewKeyStore.save(PreviewKeyMaterial(secureEnclave: secureEnclave, data: persist))
    }

    private static func loadOrCreate() -> (keystore: SecKeyKeystore, agreementSource: AgreementKeySource, usesSecureEnclave: Bool, bundle: IdentityPublicBundle, agreementPersist: Data) {
        let wantsSE = UserDefaults.standard.object(forKey: "identity.usesSE") as? Bool ?? Self.secureEnclaveSupported

        if let signingKey = KeyMaterial.loadSigningKey(),
           let agData = Keychain.load(account: "agreement.key"),
           let ag = try? KeyMaterial.restoreAgreementKey(secureEnclave: wantsSE, data: agData),
           let bundle = try? KeyMaterial.publicBundle(signingKey: signingKey, agreementKey: ag.publicKey) {
            return (SecKeyKeystore(signingKey: signingKey, publicBundle: bundle, agreementSource: ag.source), ag.source, wantsSE, bundle, agData)
        }

        // Fresh identity (pre-onboarding placeholder; createIdentity regenerates).
        do {
            let signingKey: SecKey
            do {
                signingKey = try KeyMaterial.generateSigningKey(secureEnclave: wantsSE)
            } catch {
                signingKey = try KeyMaterial.generateSigningKey(secureEnclave: false)
            }
            let actualSE = signingUsesEnclave(signingKey)
            let ag = try KeyMaterial.generateAgreementKey(secureEnclave: actualSE)
            try? Keychain.save(account: "agreement.key", data: ag.persist)
            UserDefaults.standard.set(actualSE, forKey: "identity.usesSE")
            let bundle = try KeyMaterial.publicBundle(signingKey: signingKey, agreementKey: ag.publicKey)
            return (SecKeyKeystore(signingKey: signingKey, publicBundle: bundle, agreementSource: ag.source), ag.source, actualSE, bundle, ag.persist)
        } catch {
            fatalError("Could not create identity keys: \(error)")
        }
    }

    private static func signingUsesEnclave(_ key: SecKey) -> Bool {
        // Inspect accessible attributes of the loaded key.
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: "app.meshage.key.signing",
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attrs = result as? [String: Any],
              let token = attrs[kSecAttrTokenID as String] as? String else {
            return false
        }
        return token == kSecAttrTokenIDSecureEnclave as String
    }
}
