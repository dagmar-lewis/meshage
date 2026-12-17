import MeshCore
import SwiftUI

/// Per-contact reachability surfaced in UI (PLAN §4).
enum ReachabilityState: Equatable {
    case direct(EndpointKind)
    case relayed
    case relayUnreachable
    case offline

    var label: String {
        switch self {
        case let .direct(kind): return "Direct · \(kind.label)"
        case .relayed: return "Relayed"
        case .relayUnreachable: return "Relay unreachable"
        case .offline: return "Offline"
        }
    }

    var color: Color {
        switch self {
        case .direct: return Palette.accent
        case .relayed: return Palette.relayed
        case .relayUnreachable, .offline: return Palette.textTertiary
        }
    }

    var icon: String {
        switch self {
        case .direct: return "dot.radiowaves.left.and.right"
        case .relayed: return "antenna.radiowaves.left.and.right"
        case .relayUnreachable: return "exclamationmark.triangle"
        case .offline: return "moon.zzz"
        }
    }
}

/// Message delivery state chip — legible, honest, per the glyph ladder
/// (PLAN-v5 §4.1 / Direction A: monospace means machine truth):
/// sending (clock) → sent (one check) → delivered (two-check circle) →
/// read (filled). Failed is red with an actionable hint.
enum MessageDeliveryState: String, Codable, Equatable {
    case sending
    case sent
    case delivered
    case read
    case failed

    var icon: String? {
        switch self {
        case .sending: return "clock"
        case .sent: return "checkmark"
        case .delivered: return "checkmark.circle"
        case .read: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        }
    }

    /// One plain word — the bubble shows the glyph, a failed bubble shows
    /// "Not sent" with tap-to-retry (Signal's ladder, Meshage wording).
    var label: String? {
        switch self {
        case .sending: return "Sending"
        case .sent: return "Sent"
        case .delivered: return "Delivered"
        case .read: return "Read"
        case .failed: return "Not sent"
        }
    }
}

// MARK: - Shared components

struct ConnectionBadge: View {
    let state: ReachabilityState

    var body: some View {
        HStack(spacing: Theme.Space.xxs) {
            Image(systemName: state.icon)
                .font(.system(size: 10, weight: .semibold))
            Text(state.label)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(state.color)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.vertical, 3)
        .background(state.color.opacity(0.12), in: Capsule())
    }
}

/// Identity fingerprint in scan-comparable form, monospaced (design: keys read as keys).
struct FingerprintView: View {
    let fingerprint: String
    var compact = false

    var body: some View {
        Text(fingerprint)
            .font(compact ? .system(size: 12, weight: .medium, design: .monospaced) : .system(size: 15, weight: .medium, design: .monospaced))
            .foregroundStyle(Palette.textSecondary)
            .textSelection(.enabled)
    }
}

/// The identity ribbon (Direction A signature element, PLAN-v5 §7.4): a
/// contact's fingerprint as a grouped monospaced strip with a state edge.
/// Unverified = amber edge, verified = verdigris, changed = red. Appears
/// identically in My Card, Add Contact and Contact Detail.
struct IdentityRibbon: View {
    let fingerprint: String
    /// Verification state drives the edge color (verification flow lands with
    /// the safety-number compare screen; until then contacts start unverified).
    enum State { case unverified, verified, changed }
    var state: State = .unverified

    private var edge: Color {
        switch state {
        case .unverified: return Palette.relayed
        case .verified: return Palette.accent
        case .changed: return Palette.unreachable
        }
    }

    private var stateLabel: String {
        switch state {
        case .unverified: return "Not verified"
        case .verified: return "Verified"
        case .changed: return "Identity changed"
        }
    }

    private var blocks: [String] {
        let hex = fingerprint.replacingOccurrences(of: " ", with: "")
        var result: [String] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 8, limitedBy: hex.endIndex) ?? hex.endIndex
            result.append(String(hex[index..<end]))
            index = end
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xxs) {
            HStack(spacing: Theme.Space.xs) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(edge)
                    .frame(width: 3)
                Text(stateLabel.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(edge)
                Spacer()
            }
            Text(blocks.joined(separator: " "))
                .font(.callout.monospaced())
                .foregroundStyle(Palette.textPrimary)
                .textSelection(.enabled)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.sm)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Identity fingerprint, \(stateLabel)")
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Palette.bubbleOutgoingText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.sm + 2)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .fill(configuration.isPressed ? Palette.accentPressed : Palette.accent)
            )
            // apple-design: respond on press-down, instantly, at ~0.97 scale.
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Theme.Motion.quickFade, value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var tint: Color = Palette.accent

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.sm + 2)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .fill(tint.opacity(configuration.isPressed ? 0.18 : 0.10))
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Theme.Motion.quickFade, value: configuration.isPressed)
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Palette.textTertiary)
                .padding(.bottom, Theme.Space.xs)
            Text(title)
                .font(.headline)
                .foregroundStyle(Palette.textPrimary)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.lg)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Space.xl)
    }
}

/// Section header used across Settings / Contacts — specific labels, not vague ones.
struct SectionHeader: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(Palette.textTertiary)
            .tracking(0.6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.lg)
            .padding(.bottom, Theme.Space.xxs)
    }
}
