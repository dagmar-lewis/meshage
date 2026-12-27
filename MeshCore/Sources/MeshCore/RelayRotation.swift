import Foundation

/// One link in a relay identity's rotation chain. `sender` is the identity
/// bundle (base64) that signed the next key, and `sig` is its signature over
/// `RelayRotation.message(for:)` for the bundle that followed it. The final
/// bundle after the last link is the relay's current `sender` on the challenge.
///
/// The proof rides in the challenge envelope's unsigned `relayRotations` field
/// (like `pow`), so old clients/verifiers ignore it and a client pinned to an
/// old relay key can follow the chain to the new key instead of halting.
public struct RelayRotationLink: Codable, Equatable, Hashable, Sendable {
    /// Previous relay identity bundle, base64 (`IdentityPublicBundle.base64`).
    public var sender: String
    /// ECDSA-P256 DER signature by `sender` over
    /// `RelayRotation.message(for: nextBundleBase64)`.
    public var sig: Data

    public init(sender: String, sig: Data) {
        self.sender = sender
        self.sig = sig
    }
}

public enum RelayRotation {
    /// Domain-separated message signed by the old relay key to authorize a
    /// successor bundle. Binding the full successor base64 commits to both
    /// its signing and agreement keys.
    public static func message(for newBundleBase64: String) -> Data {
        Data("meshage-relay-rotate:\(newBundleBase64)".utf8)
    }

    /// Build a rotation link from `old` to `newBundle` (signed by the old key).
    public static func link(from old: some IdentityKeystore, to newBundle: IdentityPublicBundle) throws -> RelayRotationLink {
        RelayRotationLink(
            sender: old.publicBundle.base64,
            sig: try old.sign(message(for: newBundle.base64))
        )
    }

    /// Verify `links` forms a valid chain from `pinned` to `current`.
    ///
    /// Chain layout: `links[i].sender` is the key before step `i`; the key
    /// after step `i` is `links[i + 1].sender` (or `current` for the last
    /// link). Every link's signature must verify with its predecessor's bundle
    /// over the next bundle. `pinned` must equal one of the chain's senders
    /// (possibly `current` itself, for a no-op check).
    public static func verify(
        links: [RelayRotationLink],
        pinned: IdentityPublicBundle,
        current: IdentityPublicBundle
    ) -> Bool {
        if pinned == current { return true }
        guard !links.isEmpty else { return false }
        guard let start = links.firstIndex(where: { $0.sender == pinned.base64 }) else {
            return false
        }
        var expected = pinned.base64
        for index in start..<links.count {
            let link = links[index]
            guard link.sender == expected,
                  let signer = IdentityPublicBundle(base64: link.sender) else { return false }
            let nextBase64: String
            if index + 1 < links.count {
                nextBase64 = links[index + 1].sender
            } else {
                nextBase64 = current.base64
            }
            guard let next = IdentityPublicBundle(base64: nextBase64) else { return false }
            guard signer.verify(signature: link.sig, over: message(for: next.base64)) else {
                return false
            }
            expected = next.base64
        }
        return expected == current.base64
    }
}
