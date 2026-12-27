import Crypto
import Foundation

/// Capability strings a contact card may advertise (`caps`). A sender uses
/// them to avoid sending a peer anything that peer's build cannot parse.
/// Older cards carry no `caps` at all — treat those as "v1 only".
public enum Capability {
    /// Bound (v2) sealed bodies: AEAD additional data = envelope header.
    public static let aadBody = "aad-1"
    /// Replies, reactions, remote delete, edit, disappearing timers.
    public static let rich = "rich-1"
    /// Identity handoff envelopes.
    public static let handoff = "handoff-1"
    /// Fan-out groups (`group-info` payloads).
    public static let groups = "groups-1"
    /// Live profile updates (`profile` control payloads: alias + bio).
    public static let profile = "profile-1"
    /// Linked devices: delegation announcements + multi-device fan-out.
    public static let deviceLink = "devices-1"

    /// What this build understands — advertised on every card it issues.
    public static let current: [String] = [aadBody, rich, handoff, groups, profile, deviceLink]
}

public extension ContactCard {
    /// True when the card advertises `capability`.
    func supports(_ capability: String) -> Bool {
        caps?.contains(capability) == true
    }
}

/// A contact's stored capability set: either the card's `caps` or whatever a
/// peer has since demonstrated on the wire (a bound body proves `aadBody`).
public struct PeerCapabilities: Sendable, Equatable {
    public var values: Set<String>

    public init(_ values: [String]) {
        self.values = Set(values)
    }

    public static let none = PeerCapabilities([])

    public func supports(_ capability: String) -> Bool {
        values.contains(capability)
    }

    public mutating func insert(_ capability: String) {
        values.insert(capability)
    }

    /// JSON array encoding for persistence.
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(values.sorted())).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    public init(json: String) {
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            values = []
            return
        }
        values = Set(list)
    }
}
