import Foundation
import MeshCore

/// Transport-agnostic handle for one connected WebSocket client. The Vapor
/// controller adapts `Vapor.WebSocket` to this; tests use in-memory doubles,
/// so the whole hub protocol is testable at actor level (no sockets).
public protocol ClientSocket: AnyObject, Sendable {
    /// Stable identity for session bookkeeping.
    var connectionID: String { get }
    /// Human-readable peer label (IP or "unknown") for per-IP rate limiting.
    var peer: String { get }
    /// Send raw wire bytes (one JSON envelope or relay error frame). Throws
    /// when the write fails or times out — callers treat the session as dead.
    /// Fire-and-forget writes hid dead sockets from routing.
    func send(_ data: Data) async throws
    /// Close the connection.
    func close() async
}

/// Relay-only error frames (PLAN §7): plain JSON
/// `{"relayError":"<code>","detail":"..."}`, distinct from MeshCore envelopes
/// so clients can treat them as per-message or fatal-connection errors.
public enum RelayErrorFrame: String, Sendable {
    case auth
    case badEnvelope = "bad-envelope"
    case badSignature = "bad-sig"
    case badRecipient = "bad-recipient"
    case unsupportedType = "unsupported-type"
    case quota
    case rate
    case tooLarge = "too-large"
    case alreadyAuthed = "already-authed"
    /// The hello carried no (or too little) proof of work.
    case pow

    /// Wire frame (flat, backwards compatible — see `RelayErrorNotice`): old
    /// clients parse `relayError` + `detail`; new clients also get `ref` and
    /// `retryAfterMs` so errors map back to a message and a retry delay.
    public func frame(ref: String? = nil, retryAfterMs: Int? = nil, detail: String = "") -> RelayFrame {
        .error(RelayErrorNotice(
            code: rawValue,
            ref: ref,
            detail: detail.isEmpty ? nil : detail,
            retryAfterMs: retryAfterMs
        ))
    }
}

/// A relay routing ID on the wire: 64 lowercase hex characters.
public enum RoutingID {
    public static func isValid(_ id: String) -> Bool {
        id.count == 64 && id.allSatisfy { ($0.isHexDigit && !$0.isUppercase) || $0.isNumber }
    }

    /// Short prefix safe for logs.
    public static func logPrefix(_ id: String) -> String {
        String(id.prefix(16))
    }
}
