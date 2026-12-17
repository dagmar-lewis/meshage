import SwiftUI

/// First-run identity bootstrap (PLAN §2, copy per PLAN-v5 §7.5): name, then a
/// two-card explainer of how Meshage connects (direct / relay) in plain
/// words — no cryptography jargon. Keys are generated (Secure Enclave on
/// device) when the user continues; the fingerprint becomes who you are.
struct OnboardingView: View {
    @EnvironmentObject private var identity: IdentityManager
    @State private var step = 0
    @State private var alias = ""
    @State private var isCreating = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Theme.Space.xxl)

            // Identity mark — the fingerprint IS the identity.
            VStack(spacing: Theme.Space.md) {
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(Palette.accent)
                    .padding(.bottom, Theme.Space.sm)
                Text("Meshage")
                    .font(.largeTitle.weight(.bold))
                Text("Encrypted messages straight between devices.\nNo accounts, no phone numbers, no servers reading along.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Space.xl)
            }

            Spacer()

            switch step {
            case 0: nameStep
            default: connectStep
            }
        }
        .background(Palette.background)
        .animation(Theme.Motion.defaultSpring, value: step)
    }

    // MARK: Step 1 — display name

    private var nameStep: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("Display name")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.textSecondary)
                TextField("What friends see next to your messages", text: $alias)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .padding(Theme.Space.md)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                    .submitLabel(.next)
                    .onSubmit(advanceFromName)
            }

            // How keys work — the trust story, up front.
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(Palette.accent)
                Text("Your identity is a key pair locked in the Secure Enclave. Show the fingerprint to your contacts to verify.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(Palette.unreachable)
            }

            Button(action: advanceFromName) {
                Text("Continue")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(alias.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(Theme.Space.lg)
    }

    private func advanceFromName() {
        guard !alias.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        step = 1
    }

    // MARK: Step 2 — how Meshage connects

    private var connectStep: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("How Meshage connects")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.textSecondary)

            connectCard(
                icon: "dot.radiowaves.left.and.right",
                title: "Direct, when possible",
                detail: "On the same Wi-Fi or a shared VPN, messages travel straight between devices."
            )
            connectCard(
                icon: "antenna.radiowaves.left.and.right",
                title: "Relayed, when you're apart",
                detail: "A relay holds encrypted messages while someone is offline. It can never read them."
            )

            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "bell.badge")
                    .foregroundStyle(Palette.accent)
                Text("You'll be asked to allow notifications — that's how messages reach you when the app is closed.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
            }
            .padding(.top, Theme.Space.xxs)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(Palette.unreachable)
            }

            Button(action: create) {
                if isCreating {
                    ProgressView().tint(Palette.bubbleOutgoingText)
                } else {
                    Text("Create identity")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isCreating)
        }
        .padding(Theme.Space.lg)
    }

    private func connectCard(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.sm) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Palette.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
    }

    /// Key generation is hardware-bound (Secure Enclave) — awaited in a Task
    /// so the spinner actually animates and the UI stays responsive.
    private func create() {
        let name = alias.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        isCreating = true
        Task { [identity] in
            do {
                try await identity.createIdentity(alias: name)
                await MainActor.run { isCreating = false }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    isCreating = false
                }
            }
        }
    }
}
