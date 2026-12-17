import Foundation

/// Canonical relay base URL handling — the any-URL contract (PLAN-v5 §3):
/// the app must accept whatever the operator has — a bare host, `host:port`,
/// an IPv4/IPv6 address, a `.local` mDNS name, a ts.net name, with
/// `http(s)`/`ws(s)` or no scheme at all — and produce one canonical
/// `scheme://host[:port]` base from which it derives `/ws` and `/blob/:id`.
///
/// Rules:
/// - No scheme ⇒ `https` is assumed (TLS is the norm for relays), and the
///   input is remembered as "scheme implicit" so the client may fall back to
///   plain `http` once, after a TLS handshake failure (bare-IP LAN relays
///   without certificates).
/// - `ws://`/`wss://` are aliases for `http`/`https` (the socket path is
///   derived by the client; the base is stored HTTP-shaped so blob and
///   registration requests work too).
/// - Any path, query or fragment is dropped — the relay is served at its
///   root; userinfo is stripped.
/// - A bare IPv6 literal (several colons, not already bracketed) is bracketed.
public enum RelayURL {

    public struct Normalized: Equatable, Sendable {
        /// Canonical base, e.g. `https://chat.example.com` or `http://192.168.1.10:8080`.
        public var baseURL: String
        /// True when the input carried an explicit scheme — controls whether
        /// the client may auto-fall-back to plain http after a TLS failure.
        public var schemeExplicit: Bool

        public init(baseURL: String, schemeExplicit: Bool) {
            self.baseURL = baseURL
            self.schemeExplicit = schemeExplicit
        }

        /// The derived WebSocket endpoint.
        public var webSocketURL: String {
            baseURL.hasPrefix("http://")
                ? baseURL.replacingOccurrences(of: "http://", with: "ws://") + "/ws"
                : baseURL.replacingOccurrences(of: "https://", with: "wss://") + "/ws"
        }
    }

    public static func normalize(_ raw: String) -> Normalized? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }

        let scheme: String
        var remainder: Substring
        let explicit: Bool
        if let schemeEnd = input.range(of: "://") {
            let head = String(input[..<schemeEnd.lowerBound]).lowercased()
            switch head {
            case "http", "ws": scheme = "http"
            case "https", "wss": scheme = "https"
            default: return nil
            }
            remainder = input[schemeEnd.upperBound...]
            explicit = true
        } else {
            scheme = "https"
            remainder = input[...]
            explicit = false
        }

        // Authority only: drop path/query/fragment and trailing slashes.
        var authority = String(remainder).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let slash = authority.firstIndex(of: "/") {
            authority = String(authority[..<slash])
        }
        // Strip userinfo ("user:pass@host").
        if let at = authority.lastIndex(of: "@") {
            let after = authority.index(after: at)
            authority = String(authority[after...])
        }
        guard !authority.isEmpty else { return nil }

        // Bracket a bare IPv6 literal (multiple colons, not already bracketed).
        if !authority.hasPrefix("["), authority.filter({ $0 == ":" }).count > 1 {
            authority = "[\(authority)]"
        }

        guard let components = URLComponents(string: "\(scheme)://\(authority)"),
              let host = components.host, !host.isEmpty else {
            return nil
        }

        var canonical = "\(scheme)://\(host)"
        // Default ports are dropped for cleanliness; anything else is kept.
        let isDefaultPort = (port: components.port, scheme: scheme) == (443, "https") || (port: components.port, scheme: scheme) == (80, "http")
        if let port = components.port, !isDefaultPort {
            canonical += ":\(port)"
        }
        return Normalized(baseURL: canonical, schemeExplicit: explicit)
    }
}
