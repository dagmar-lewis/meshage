import Foundation

/// One way a peer might be reachable (PLAN §3). Endpoints in contact cards are
/// *connection hints*, not identity — identity is the pinned key.
public enum EndpointKind: String, Codable, Sendable, CaseIterable {
    /// Tailscale 100.x IP / MagicDNS name.
    case tailnet
    /// NetBird-managed WireGuard IP / DNS name.
    case netbird
    /// IP from a plain WireGuard config (no DNS — cards carry IPs).
    case wireguard
    /// Same Wi-Fi / Ethernet, discovered via Bonjour.
    case lan
    /// Public IP / port-forwarded listener, or a relay URL.
    case `public`

    /// Human-readable label used by UI and logs.
    public var label: String {
        switch self {
        case .tailnet: return "Tailnet"
        case .netbird: return "NetBird"
        case .wireguard: return "WireGuard"
        case .lan: return "Local Wi-Fi"
        case .public: return "Public"
        }
    }
}

/// A single `{kind, host, port}` reachability hint from a contact card or an
/// `endpoints` update envelope.
public struct Endpoint: Codable, Sendable, Equatable, Hashable {
    public var kind: EndpointKind
    public var host: String
    public var port: Int

    public init(kind: EndpointKind, host: String, port: Int = ChatProtocol.defaultPort) {
        self.kind = kind
        self.host = host
        self.port = port
    }

    public var displayString: String {
        "\(kind.rawValue)://\(host):\(port)"
    }
}
