import CryptoKit
import Foundation
import MeshCore

/// Safety-number comparison for two identities (PLAN §2).
///
/// Order-independent: both fingerprints are sorted lexicographically before
/// hashing, so both devices derive the same number regardless of who asks. The
/// number changes whenever either identity key is replaced.
enum SafetyNumber {
    /// A deterministic, order-independent 60-digit safety number for two identities.
    static func compute(my: IdentityPublicBundle, peer: IdentityPublicBundle) -> String {
        guard let mine = my.fingerprint, let theirs = peer.fingerprint else { return "" }
        return compute(fingerprintA: mine, fingerprintB: theirs)
    }

    /// Same, from routing-id fingerprints (20-byte `Data`) directly.
    static func compute(fingerprintA: Data, fingerprintB: Data) -> String {
        guard !fingerprintA.isEmpty, !fingerprintB.isEmpty else { return "" }

        let aFirst = fingerprintA.lexicographicallyPrecedes(fingerprintB)
        let first = aFirst ? fingerprintA : fingerprintB
        let second = aFirst ? fingerprintB : fingerprintA
        var combined = Data()
        combined.reserveCapacity(first.count + second.count)
        combined.append(first)
        combined.append(second)

        let digest = Data(SHA256.hash(data: combined))
        var groups: [String] = []
        groups.reserveCapacity(12)
        for index in 0..<12 {
            var input = digest
            input.append(UInt8(index))
            let expanded = Array(SHA256.hash(data: input))
            let value = (UInt32(expanded[0]) << 24)
                | (UInt32(expanded[1]) << 16)
                | (UInt32(expanded[2]) << 8)
                | UInt32(expanded[3])
            groups.append(String(format: "%05d", Int(value % 100_000)))
        }
        return groups.joined(separator: " ")
    }
}
