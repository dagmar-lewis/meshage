import Crypto
import Foundation

/// Portable SHA-256 helpers used by relay blob/content authentication,
/// signed-card publishing and tests. `hexString` is lowercase.
public enum Hashing {
    /// Lowercase hex SHA-256 of `data`.
    public static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).hexString
    }

    /// Lowercase hex SHA-256 of a UTF-8 string.
    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }
}

/// Incremental SHA-256 for streamed uploads (files that never sit in memory
/// whole). Finalizes once; create a new hasher per stream.
public struct SHA256Stream: Sendable {
    private var hasher = SHA256()

    public init() {}

    public mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    public mutating func finalizeHex() -> String {
        let copy = hasher
        return Data(copy.finalize()).hexString
    }

    public mutating func update(bytes: [UInt8]) {
        hasher.update(data: Data(bytes))
    }
}
