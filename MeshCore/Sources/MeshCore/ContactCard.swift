import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Contact card v2 (PLAN §2): identity pubkey + fingerprint, display alias,
/// relay URL, endpoint hints, optional Tailscale share-invite link.
///
/// Transport-independent identity bootstrap — the same card works whether the
/// peers will ever connect via Tailscale, NetBird, plain WireGuard, or LAN only.
public struct ContactCard: Codable, Sendable, Equatable {
    /// Card format version (2 per plan).
    public var v: Int
    /// Identity public bundle (base64 canonical encoding).
    public var pub: String
    /// Display alias — cosmetic only.
    public var alias: String
    /// Preferred relay URL (https), used for store-and-forward.
    public var relay: String?
    /// Reachability hints, ordered by owner's preference.
    public var endpoints: [Endpoint]
    /// Optional Tailscale node-share invite for this chat node.
    public var tailscaleInvite: String?
    /// Protocol capabilities this build supports (`Capability` strings). Absent
    /// on cards from older builds — senders then stick to the v1 payload set.
    public var caps: [String]?
    /// Optional short profile bio (≤140 chars), shared on the card and updated
    /// live via `profile` control payloads. Cosmetic, unsigned metadata like alias.
    public var bio: String?
    /// Ordered relay failover list (primary first). `relay` stays the primary
    /// for older builds; this additive field lets peers route to a backup
    /// relay when the primary is unreachable.
    public var relays: [String]?

    enum CodingKeys: String, CodingKey {
        case v, pub, alias, relay, endpoints
        case tailscaleInvite = "tsInvite"
        case caps
        case bio
        case relays
    }

    public init(
        pub: String,
        alias: String,
        relay: String? = nil,
        endpoints: [Endpoint] = [],
        tailscaleInvite: String? = nil,
        caps: [String]? = Capability.current,
        bio: String? = nil,
        relays: [String]? = nil
    ) {
        self.v = 2
        self.pub = pub
        self.alias = alias
        self.relay = relay
        self.endpoints = endpoints
        self.tailscaleInvite = tailscaleInvite
        self.caps = caps
        self.bio = bio
        self.relays = relays
    }

    /// Every relay this card advertises, primary first, de-duplicated.
    public var allRelays: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for url in [relay].compactMap({ $0 }) + (relays ?? []) where seen.insert(url).inserted {
            out.append(url)
        }
        return out
    }

    // MARK: Derived

    /// Decoded identity bundle. Fails the card if malformed.
    public var identity: IdentityPublicBundle? {
        IdentityPublicBundle(base64: pub)
    }

    /// Validate structure: decodeable bundle, sane alias, plausible relay URL.
    public func validate() throws {
        guard identity != nil else {
            throw MeshCoreError.cardDecodeFailure("identity bundle malformed")
        }
        guard !alias.isEmpty, alias.count <= 64 else {
            throw MeshCoreError.cardDecodeFailure("alias must be 1–64 characters")
        }
        if let relay, !(relay.hasPrefix("https://") || relay.hasPrefix("http://")) {
            throw MeshCoreError.cardDecodeFailure("relay URL must be http(s)")
        }
        for backup in relays ?? [] where !(backup.hasPrefix("https://") || backup.hasPrefix("http://")) {
            throw MeshCoreError.cardDecodeFailure("relay URLs must be http(s)")
        }
        if let bio, bio.count > 140 {
            throw MeshCoreError.cardDecodeFailure("bio must be 140 characters or fewer")
        }
    }
}

/// Encode/decode cards for QR codes, share sheets, and short links.
public enum CardCodec {

    /// URL scheme for QR payloads: `meshage://card?d=<base64url(json)>`.
    /// Base64url keeps QR payload compact and alphanumeric-heavy.
    public static func qrPayload(for card: ContactCard) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(card)
        let b64 = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "meshage://card?d=\(b64)"
    }

    /// Parse a scanned string. Accepts the QR scheme, a bare base64/json card,
    /// a relay invite (`meshage://relay?url=…`), or a short-link URL
    /// (returned as `.link` for the caller to fetch).
    public enum Parsed: Sendable, Equatable {
        case card(ContactCard)
        case link(URL)
        case relayInvite(URL)
    }

    /// Invite QR payload for a relay: `meshage://relay?url=<percent-encoded>`.
    public static func relayInvitePayload(for relayURL: String) -> String {
        var components = URLComponents()
        components.scheme = "meshage"
        components.host = "relay"
        components.queryItems = [URLQueryItem(name: "url", value: relayURL)]
        return components.string ?? "meshage://relay?url=\(relayURL)"
    }

    public static func parse(_ raw: String) throws -> Parsed {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("meshage://relay") {
            guard let url = URL(string: trimmed),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let rawURL = components.queryItems?.first(where: { $0.name == "url" })?.value,
                  let relay = URL(string: rawURL), relay.scheme != nil else {
                throw MeshCoreError.cardDecodeFailure("bad relay invite")
            }
            return .relayInvite(relay)
        }

        if trimmed.hasPrefix("meshage://card") {
            guard let url = URL(string: trimmed),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let d = components.queryItems?.first(where: { $0.name == "d" })?.value else {
                throw MeshCoreError.cardDecodeFailure("bad card URL")
            }
            return .card(try decodeBase64URL(d))
        }

        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            guard let url = URL(string: trimmed) else {
                throw MeshCoreError.cardDecodeFailure("bad link URL")
            }
            // Short link or direct .json card URL — caller fetches it.
            return .link(url)
        }

        // Bare payload (base64url/base64 or raw JSON).
        if trimmed.hasPrefix("{") {
            return .card(try decodeJSON(Data(trimmed.utf8)))
        }
        return .card(try decodeBase64URL(trimmed))
    }

    /// Fetch a short-link / hosted card and parse it. Uses the completion-based
    /// API wrapped in a continuation — identical behavior on macOS/iOS and Linux.
    public static func fetch(_ url: URL) async throws -> ContactCard {
        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: url) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, let response {
                    continuation.resume(returning: (data, response))
                } else {
                    continuation.resume(throwing: MeshCoreError.cardDecodeFailure("empty card response"))
                }
            }.resume()
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MeshCoreError.cardDecodeFailure("card link fetch failed")
        }
        // Hosted card may be JSON or the QR payload form.
        if let text = String(data: data, encoding: .utf8) {
            if text.contains("\"pub\"") { return try decodeJSON(data) }
            return try decodeBase64URL(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        throw MeshCoreError.cardDecodeFailure("card link returned no text")
    }

    // MARK: Internals

    static func decodeJSON(_ data: Data) throws -> ContactCard {
        let card = try JSONDecoder().decode(ContactCard.self, from: data)
        try card.validate()
        return card
    }

    static func decodeBase64URL(_ s: String) throws -> ContactCard {
        var b64 = s
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else {
            throw MeshCoreError.cardDecodeFailure("payload is not base64")
        }
        return try decodeJSON(data)
    }
}
