import MeshCore
import SwiftUI
import UIKit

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

    var shortLabel: String {
        switch self {
        case .direct: return "Direct"
        case .relayed: return "Relayed"
        case .relayUnreachable: return "No relay"
        case .offline: return "Offline"
        }
    }

    var color: Color {
        switch self {
        case .direct: return Palette.direct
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

/// Message delivery state — legible, honest, per the glyph ladder:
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

// MARK: - Glass & surface modifiers

extension View {
    /// Floating functional chrome (composer, pills, floating controls).
    /// Liquid Glass on iOS 26+, native thin material before that. Never use
    /// this on content-layer cards or bubbles (Apple HIG: materials, 2025).
    func glassSurface<S: InsettableShape>(in shape: S, interactive: Bool = false) -> some View {
        modifier(GlassSurfaceChrome(shape: shape, interactive: interactive))
    }

    /// Standard content-layer card: flat surface, hairline, soft lift.
    func cardSurface(
        radius: CGFloat = Theme.Radius.card,
        fill: Color = Palette.surface
    ) -> some View {
        self
            .background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Palette.separator, lineWidth: 0.75)
            )
            .shadow(color: Palette.shadow, radius: 14, y: 4)
    }
}

/// Floating functional chrome: Liquid Glass on iOS 26+, thin material before.
private struct GlassSurfaceChrome<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if interactive {
                content.glassEffect(.regular.interactive(), in: shape)
            } else {
                content.glassEffect(.regular, in: shape)
            }
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Palette.glassHairline, lineWidth: 0.75))
                .shadow(color: Palette.shadow, radius: 18, y: 8)
        }
    }
}

/// Hairline that respects both appearances.
struct Hairline: View {
    var inset: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(Palette.separator)
            .frame(height: 0.75)
            .padding(.leading, inset)
            .accessibilityHidden(true)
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
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(state.color)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.vertical, 3)
        .background(state.color.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connection: \(state.label)")
    }
}

/// Compact status pill (relayed / direct / etc.) used inside rows and cards.
struct StatusChip: View {
    let text: String
    var systemImage: String? = nil
    var tint: Color = Palette.textSecondary
    var filled: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(filled ? Palette.onAccent : tint)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.vertical, 4)
        .background(
            filled ? tint : tint.opacity(0.12),
            in: Capsule()
        )
    }
}

/// Identity fingerprint in scan-comparable form, monospaced (keys read as keys).
struct FingerprintView: View {
    let fingerprint: String
    var compact = false

    var body: some View {
        Text(fingerprint)
            .font(compact
                  ? Theme.Mono.font(.footnote, weight: .medium)
                  : Theme.Mono.font(.callout, weight: .medium))
            .tracking(compact ? 0.2 : 0.5)
            .foregroundStyle(compact ? Palette.textSecondary : Palette.textPrimary)
            .textSelection(.enabled)
    }
}

/// The identity ribbon — a contact's fingerprint as a grouped monospaced strip
/// with a state edge (unverified / verified / changed). Meshage's signature
/// artefact: identical in My Card, Add Contact, Contact detail and Verify.
struct IdentityRibbon: View {
    let fingerprint: String
    /// Verification state drives the edge colour.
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

    private var stateIcon: String {
        switch state {
        case .unverified: return "questionmark.seal"
        case .verified: return "checkmark.seal.fill"
        case .changed: return "exclamationmark.triangle.fill"
        }
    }

    /// Four-character groups read quickly aloud and survive line wraps.
    private var groups: String {
        let hex = fingerprint.replacingOccurrences(of: " ", with: "")
        var result: [String] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            result.append(String(hex[index..<end]))
            index = end
        }
        return result.joined(separator: " ")
    }

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(edge)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 10)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: stateIcon)
                        .font(.system(size: 12, weight: .semibold))
                    Text(stateLabel.uppercased())
                        .font(.system(.caption2, design: .default).weight(.semibold))
                        .tracking(0.9)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(edge)

                Text(groups)
                    .font(Theme.Mono.font(.callout, weight: .medium))
                    .tracking(0.5)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, Theme.Space.sm)
        }
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Palette.separator, lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Identity fingerprint, \(stateLabel): \(groups)")
    }
}

/// Initials avatar on a deterministic soft tint — recognisable without storing
/// photos. No photos leave the device, so colour carries personality instead.
struct AvatarView: View {
    let alias: String
    var size: CGFloat = 48
    /// Stable seed (routing ID) so a rename doesn't change someone's colour.
    var seed: String? = nil

    private var initials: String {
        let words = alias
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        if words.count >= 2 {
            return (String(words[0].prefix(1)) + String(words[1].prefix(1))).uppercased()
        }
        if let first = words.first, let ch = first.first {
            return String(ch).uppercased()
        }
        return "?"
    }

    var body: some View {
        let tint = Palette.avatarTint(for: seed ?? alias)
        ZStack {
            Circle().fill(tint.fill)
            Text(initials)
                .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                .foregroundStyle(tint.ink)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
        .frame(width: size, height: size)
        .overlay(
            Circle().strokeBorder(tint.ink.opacity(0.10), lineWidth: 0.75)
        )
        .accessibilityHidden(true)
    }
}

/// Rounded-square glyph tile (settings rows, empty states, scanner).
struct IconTile: View {
    let systemImage: String
    var tint: Color = Palette.accent
    var size: CGFloat = 36

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                tint.opacity(0.12),
                in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// Primary action: solid verdigris, responds on press-down.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Palette.onAccent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.sm + 2)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(configuration.isPressed ? Palette.accentPressed : Palette.accent)
            )
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(Theme.Motion.quickFade, value: configuration.isPressed)
    }
}

/// Secondary action: soft tinted fill, no border noise.
struct SecondaryButtonStyle: ButtonStyle {
    var tint: Color = Palette.accent
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.sm + 2)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(tint.opacity(configuration.isPressed ? 0.20 : 0.11))
            )
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(Theme.Motion.quickFade, value: configuration.isPressed)
    }
}

/// List-row button feedback for custom scroll content.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? Palette.surfaceSunken.opacity(0.55) : Color.clear
            )
            .contentShape(Rectangle())
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            IconTile(systemImage: icon, tint: Palette.accent, size: 64)
                .padding(.bottom, Theme.Space.xxs)
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Space.xl)
    }
}

/// Section header used across Settings / Contacts — specific labels, not vague.
struct SectionHeader: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.9)
            .foregroundStyle(Palette.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.top, Theme.Space.lg)
            .padding(.bottom, Theme.Space.xs)
    }
}

struct LabeledRow: View {
    let label: String
    let value: String
    var monospacedValue = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Text(label)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Theme.Space.sm)
            Text(value)
                .font(monospacedValue
                      ? Theme.Mono.font(.footnote, weight: .medium)
                      : .body)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Copy confirmation / status toast used after actions.
struct StatusToast: View {
    enum Kind { case success(String), error(String) }

    let kind: Kind

    private var content: (text: String, icon: String, tint: Color) {
        switch kind {
        case let .success(text): return (text, "checkmark.circle.fill", Palette.accent)
        case let .error(text): return (text, "exclamationmark.triangle.fill", Palette.unreachable)
        }
    }

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: content.icon)
                .font(.subheadline.weight(.semibold))
            Text(content.text)
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(content.tint)
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .glassSurface(in: Capsule())
        .accessibilityElement(children: .combine)
    }
}
