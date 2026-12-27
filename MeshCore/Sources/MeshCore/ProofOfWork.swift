import Crypto
import Foundation

/// Hashcash-style proof of work for relay registration (PLAN.md §7 "PoW
/// quota"): SHA-256(challenge ‖ subject ‖ nonce) must have at least
/// `difficulty` leading zero bits.
///
/// - `challenge` is the relay's fresh random nonce, so work can neither be
///   replayed across connections nor precomputed.
/// - `subject` is the client's identity bundle, so one solution authenticates
///   exactly one identity.
/// The cost is exponential in `difficulty` (≈ 2^difficulty hashes); 0 disables.
public enum ProofOfWork {
    /// Nonce width on the wire: 8-byte big-endian counter, base64 in `Envelope.powNonce`.
    public static let nonceLength = 8

    /// Find a nonce. Throws `CancellationError` when the surrounding task is
    /// cancelled. Callers should run this off the main actor.
    public static func solve(challenge: Data, subject: Data, difficulty: Int) throws -> Data {
        guard difficulty > 0 else { return Data(repeating: 0, count: nonceLength) }
        var input = Data()
        input.append(challenge)
        input.append(subject)
        let prefixCount = input.count
        var nonce: UInt64 = 0
        while true {
            if nonce & 0x3FFF == 0, Task.isCancelled { throw CancellationError() }
            input.append(UInt64(nonce).bigEndianBytes)
            if leadingZeroBits(Data(SHA256.hash(data: input))) >= difficulty {
                return UInt64(nonce).bigEndianBytes
            }
            input.removeSubrange(prefixCount...)
            nonce &+= 1
        }
    }

    /// True when `nonce` solves the challenge at `difficulty`.
    public static func verify(challenge: Data, subject: Data, difficulty: Int, nonce: Data) -> Bool {
        guard difficulty > 0 else { return true }
        guard nonce.count == nonceLength else { return false }
        var input = Data()
        input.append(challenge)
        input.append(subject)
        input.append(nonce)
        return leadingZeroBits(Data(SHA256.hash(data: input))) >= difficulty
    }

    /// Number of leading zero bits in a digest.
    public static func leadingZeroBits(_ digest: Data) -> Int {
        var bits = 0
        for byte in digest {
            if byte == 0 {
                bits += 8
                continue
            }
            bits += byte.leadingZeroBitCount
            break
        }
        return bits
    }
}
