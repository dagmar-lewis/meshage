import MeshCore
import SwiftUI

/// First-run identity bootstrap (PLAN §2, copy per PLAN-v5 §7.5): name, then a
/// two-card explainer of how Meshage connects (direct / relay) in plain
/// words — no cryptography jargon. Keys are generated (Secure Enclave on
/// device) when the user continues; the fingerprint becomes who you are.
struct OnboardingView: View {
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var app: AppEnvironment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = 0
    @State private var alias = ""
    @State private var relay = ""
    @State private var isCreating = false
    @State private var error: String?
    @State private var showLinkDevice = false

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Space.lg) {
                brandHeader
                progressIndicator

                ZStack(alignment: .top) {
                    if step == 0 {
                        nameStep
                            .transition(stepTransition(forward: true))
                    } else {
                        connectStep
                            .transition(stepTransition(forward: false))
                    }
                }
                .animation(reduceMotion ? nil : Theme.Motion.defaultSpring, value: step)

                Button {
                    showLinkDevice = true
                } label: {
                    Label("Link to an existing device", systemImage: "ipad.and.iphone")
                }
                .buttonStyle(SecondaryButtonStyle())
                .padding(.top, Theme.Space.xs)
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, Theme.Space.lg)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Palette.background.ignoresSafeArea())
        .sheet(isPresented: $showLinkDevice) {
            LinkDeviceView()
        }
    }

    private func stepTransition(forward: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // MARK: Brand + progress

    private var brandHeader: some View {
        VStack(spacing: Theme.Space.sm) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Palette.accent)
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(Palette.onAccent)
            }
            .frame(width: 72, height: 72)
            .shadow(color: Palette.shadow, radius: 16, y: 6)

            VStack(spacing: Theme.Space.xxs) {
                Text("Meshage")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(Palette.textPrimary)
                Text("Encrypted messages straight between devices.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(.top, Theme.Space.xs)
    }

    private var progressIndicator: some View {
        VStack(spacing: Theme.Space.xs) {
            HStack(spacing: 6) {
                ForEach(0..<2) { index in
                    Capsule()
                        .fill(index <= step ? Palette.accent : Palette.separatorStrong)
                        .frame(height: 4)
                        .animation(Theme.Motion.quickSpring, value: step)
                }
            }
            Text(step == 0 ? "Step 1 of 2 · Your name" : "Step 2 of 2 · How you connect")
                .font(.caption.weight(.medium))
                .foregroundStyle(Palette.textSecondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(step == 0 ? "Step 1 of 2, your name" : "Step 2 of 2, how you connect")
    }

    // MARK: Step 1 — display name

    private var nameStep: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text("What should people call you?")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Palette.textPrimary)
                Text("This is the name your contacts see. You can change it whenever you like.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // A small mirror of who they'll be — a taste of the product before committing.
            VStack(spacing: Theme.Space.xs) {
                AvatarView(alias: previewAlias, size: 84)
                    .shadow(color: Palette.shadow, radius: 12, y: 5)
                Text(previewAlias == "?" ? "Your avatar will appear here" : "This is how you'll appear")
                    .font(.footnote)
                    .foregroundStyle(Palette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.sm)

            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("Display name")
                    .font(.caption.weight(.semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(Palette.textTertiary)
                TextField("What friends see next to your messages", text: $alias)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .foregroundStyle(Palette.textPrimary)
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    .submitLabel(.next)
                    .onSubmit(advanceFromName)
                    .autocorrectionDisabled()
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.card)

            HStack(alignment: .top, spacing: Theme.Space.sm) {
                IconTile(systemImage: "checkmark.shield.fill", tint: Palette.accent, size: 34)
                Text("Your identity is a key pair locked in the Secure Enclave. No account, no phone number.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Theme.Space.xxs)

            Button {
                advanceFromName()
            } label: {
                Text("Continue")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(trimmedAlias.isEmpty)
            .padding(.top, Theme.Space.xxs)
        }
    }

    private var trimmedAlias: String {
        alias.trimmingCharacters(in: .whitespaces)
    }

    private var previewAlias: String {
        trimmedAlias.isEmpty ? "?" : trimmedAlias
    }

    private func advanceFromName() {
        guard !trimmedAlias.isEmpty else { return }
        Haptics.selection()
        step = 1
    }

    // MARK: Step 2 — how Meshage connects

    private var connectStep: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text("How Meshage connects")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Palette.textPrimary)
                Text("No accounts, no phone numbers, no company reading along.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                connectRow(
                    icon: "dot.radiowaves.left.and.right",
                    title: "Direct, when possible",
                    detail: "On the same Wi-Fi or a shared VPN, messages travel straight between devices."
                )
                SettingsMiniDivider()
                connectRow(
                    icon: "antenna.radiowaves.left.and.right",
                    title: "Relayed, when you're apart",
                    detail: "A relay holds encrypted messages while someone is offline. It can never read them."
                )
            }
            .padding(.vertical, Theme.Space.xxs)
            .cardSurface(radius: Theme.Radius.card)

            // Relay (optional): the one URL a self-hoster needs at first run.
            // Empty = the built-in default (or none); it can always change
            // later in Settings → Relay.
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("Relay (optional)")
                    .font(.caption.weight(.semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(Palette.textTertiary)
                TextField("relay.example.com — or leave empty", text: $relay)
                    .textFieldStyle(.plain)
                    .font(Theme.Mono.font(.footnote, weight: .medium))
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                if let normalized = RelayURL.normalize(relay), normalized.baseURL != relay.trimmingCharacters(in: .whitespaces) {
                    Text("Will connect to \(normalized.baseURL)")
                        .font(.caption)
                        .foregroundStyle(Palette.textTertiary)
                } else if !relay.trimmingCharacters(in: .whitespaces).isEmpty, RelayURL.normalize(relay) == nil {
                    Text("That doesn't look like a relay address.")
                        .font(.caption)
                        .foregroundStyle(Palette.unreachable)
                }
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.card)

            HStack(alignment: .top, spacing: Theme.Space.sm) {
                IconTile(systemImage: "bell.badge.fill", tint: Palette.accent, size: 34)
                Text("You'll be asked to allow notifications — that's how messages reach you when the app is closed.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Theme.Space.xxs)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.unreachable)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Theme.Space.xs) {
                Button {
                    Haptics.selection()
                    step = 0
                } label: {
                    Text("Back")
                }
                .buttonStyle(SecondaryButtonStyle(tint: Palette.textSecondary))
                .frame(width: 96)
                .disabled(isCreating)

                Button(action: create) {
                    if isCreating {
                        ProgressView().tint(Palette.onAccent)
                    } else {
                        Text("Create identity")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isCreating || relayIsInvalid)
            }
            .padding(.top, Theme.Space.xxs)
        }
    }

    private var relayIsInvalid: Bool {
        let trimmed = relay.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && RelayURL.normalize(trimmed) == nil
    }

    private func connectRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.sm) {
            IconTile(systemImage: icon, tint: Palette.accent, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
    }

    /// Key generation is hardware-bound (Secure Enclave) — awaited in a Task
    /// so the spinner actually animates and the UI stays responsive.
    private func create() {
        let name = trimmedAlias
        guard !name.isEmpty, !relayIsInvalid else { return }
        let trimmedRelay = relay.trimmingCharacters(in: .whitespaces)
        if let normalized = RelayURL.normalize(trimmedRelay) {
            app.store.setSetting(SettingKey.relayURL, normalized.baseURL)
            app.store.setSetting(SettingKey.relayURLImplicit, normalized.schemeExplicit ? nil : "1")
        }
        isCreating = true
        Task { [identity] in
            do {
                try await identity.createIdentity(alias: name)
                await MainActor.run {
                    isCreating = false
                    Haptics.contactAdded()
                }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    isCreating = false
                    Haptics.error()
                }
            }
        }
    }
}

/// Inline hairline that matches the onboarding cards (local to this screen).
private struct SettingsMiniDivider: View {
    var body: some View {
        Hairline(inset: Theme.Space.md + 36 + Theme.Space.sm)
    }
}
