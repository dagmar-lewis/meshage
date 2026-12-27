import Crypto
import Foundation
import Security

/// The material the Notification Service Extension needs to open the sealed
/// preview a push carries (PLAN-v5 §6.4 / decision D2): the identity's
/// agreement key, shared between the app and its extension.
///
/// Two channels, same content:
/// - the Keychain in a shared access group (`keychain-access-groups`
///   entitlement on both targets) — the real path on a signed device build;
/// - a protected file in the App Group container — works in simulator and
///   team-less builds, where the access-group entitlement is not effective.
///
/// What is stored is the key's persisted representation, exactly what the app
/// already keeps in its own Keychain entry: for a Secure Enclave key that is
/// an opaque, enclave-bound blob (not key material); for a software key the
/// raw bytes, behind a 0600 permissions + data-protection file in a container
/// only Meshage and its extension can read.
struct PreviewKeyMaterial: Codable, Equatable {
    /// True when `data` is a Secure Enclave `dataRepresentation`.
    var secureEnclave: Bool
    var data: Data
}

enum PreviewKeyStore {
    static let keychainAccount = "agreement.key.preview"
    static let appGroup = "group.app.meshage"
    static let fileName = "preview-key.json"

    /// The shared keychain access group, from Info.plist (`$(AppIdentifierPrefix)…`).
    static var keychainGroup: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "MeshageKeychainGroup") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func save(_ material: PreviewKeyMaterial) {
        guard let payload = try? JSONEncoder().encode(material) else { return }

        if let group = keychainGroup {
            var query = keychainQuery(group: group)
            SecItemDelete(query as CFDictionary)
            query[kSecValueData as String] = payload
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(query as CFDictionary, nil)
        }

        guard let url = fileURL() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? payload.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func load() -> PreviewKeyMaterial? {
        if let group = keychainGroup {
            var query = keychainQuery(group: group)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
               let data = result as? Data,
               let material = try? JSONDecoder().decode(PreviewKeyMaterial.self, from: data) {
                return material
            }
        }
        if let url = fileURL(), let data = try? Data(contentsOf: url),
           let material = try? JSONDecoder().decode(PreviewKeyMaterial.self, from: data) {
            return material
        }
        return nil
    }

    /// Keychain entry in the shared group. Returns nil-safe empty query when
    /// the group is unset (the file fallback then carries the material alone).
    private static func keychainQuery(group: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.meshage.identity",
            kSecAttrAccount as String: keychainAccount,
            kSecAttrAccessGroup as String: group,
        ]
    }

    // MARK: Known senders

    /// Routing ids of the device's contacts, written by the app whenever the
    /// contact list changes. The extension shows a preview only for these
    /// signers: a consistent preview signed by a stranger's key is still a
    /// stranger's preview (a message request), not a notification worth text.
    static func knownSenders() -> Set<String> {
        guard let url = containerURL()?.appendingPathComponent("known-senders.json"),
              let data = try? Data(contentsOf: url),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }

    static func setKnownSenders(_ ids: Set<String>) {
        guard let container = containerURL() else { return }
        try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let url = container.appendingPathComponent("known-senders.json")
        let sorted = ids.sorted()
        guard let data = try? JSONEncoder().encode(sorted) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func containerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    private static func fileURL() -> URL? {
        containerURL()?.appendingPathComponent(fileName)
    }
}
