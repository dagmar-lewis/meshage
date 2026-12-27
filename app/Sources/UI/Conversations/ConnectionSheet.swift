import SwiftUI

/// Plain-language connection sheet: what path messages take right now and
/// what the relay can (and cannot) see. Tapped from the Chats banner.
struct ConnectionSheet: View {
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    private var relayAddress: String {
        if let configured = store.setting("relay.url"), !configured.isEmpty {
            return configured
        }
        if let fallback = RelayDefaults.defaultURL, !fallback.isEmpty {
            return fallback
        }
        return "Not set"
    }

    private var status: (title: String, detail: String, icon: String, tint: Color) {
        switch messages.relayState {
        case .connected:
            return (
                "Connected to relay",
                "Messages can wait for you while you're offline.",
                "checkmark.circle.fill",
                Palette.accent
            )
        case .connecting:
            return (
                "Connecting…",
                "Finding your relay now.",
                "antenna.radiowaves.left.and.right",
                Palette.relayed
            )
        case let .failed(reason):
            return (
                "Relay unreachable",
                reason,
                "exclamationmark.triangle.fill",
                Palette.unreachable
            )
        case .idle:
            return (
                "No relay configured",
                "Direct delivery still works on a shared network.",
                "minus.circle",
                Palette.textTertiary
            )
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Connection")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Palette.textPrimary)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(Palette.textSecondary)
                            .frame(width: 30, height: 30)
                            .background(Palette.surfaceSunken, in: Circle())
                    }
                    .accessibilityLabel("Close")
                }

                statusCard

                routeCard

                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("Relay")
                        .font(.caption.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(Palette.textTertiary)
                    Text(relayAddress)
                        .font(Theme.Mono.font(.footnote, weight: .medium))
                        .foregroundStyle(Palette.textPrimary)
                        .textSelection(.enabled)
                        .padding(.horizontal, Theme.Space.sm)
                        .padding(.vertical, Theme.Space.xs + 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    Text("Change it any time in Settings → Relay.")
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .padding(Theme.Space.lg)
        }
        .background(Palette.background)
    }

    private var statusCard: some View {
        HStack(alignment: .top, spacing: Theme.Space.sm) {
            Image(systemName: status.icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(status.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                Text(status.detail)
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .cardSurface(radius: Theme.Radius.lg)
    }

    private var routeCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .top, spacing: 0) {
                routeNode(
                    icon: "iphone.gen3",
                    label: "This device",
                    tint: Palette.accent
                )
                routeLink(active: linkIsActive)
                routeNode(
                    icon: "antenna.radiowaves.left.and.right",
                    label: "Relay",
                    tint: status.tint
                )
                routeLink(active: linkIsActive)
                routeNode(
                    icon: "person.2.fill",
                    label: "Contacts",
                    tint: Palette.accent
                )
            }
            .padding(.top, Theme.Space.xxs)

            Text("End-to-end encrypted on every path. The relay only routes sealed envelopes — it can't read them.")
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.md)
        .cardSurface(radius: Theme.Radius.lg)
    }

    private var linkIsActive: Bool {
        switch messages.relayState {
        case .connected, .connecting: return true
        case .failed, .idle: return false
        }
    }

    private func routeNode(icon: String, label: String, tint: Color) -> some View {
        VStack(spacing: Theme.Space.xs) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 48, height: 48)
                .background(tint.opacity(0.12), in: Circle())
                .overlay(Circle().strokeBorder(tint.opacity(0.18), lineWidth: 0.75))
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private func routeLink(active: Bool) -> some View {
        Capsule()
            .fill(active ? Palette.accent.opacity(0.55) : Palette.separatorStrong)
            .frame(height: 2)
            .frame(maxWidth: 36)
            .padding(.top, 23)
            .accessibilityHidden(true)
    }
}
