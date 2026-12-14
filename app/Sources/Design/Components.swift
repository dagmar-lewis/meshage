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

/// Message delivery state chip — small, quiet, only visible when informative.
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
        case .failed: return "exclamationmark.circle"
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
