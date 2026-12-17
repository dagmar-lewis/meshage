import SwiftUI

/// First-run identity bootstrap (PLAN §2): pick a display alias, keys are
/// generated (Secure Enclave on device), the fingerprint becomes who you are.
struct OnboardingView: View {
    @EnvironmentObject private var identity: IdentityManager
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
                        .submitLabel(.done)
                        .onSubmit(create)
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

                Button(action: create) {
                    if isCreating {
                        ProgressView().tint(Palette.bubbleOutgoingText)
                    } else {
                        Text("Create identity")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(alias.trimmingCharacters(in: .whitespaces).isEmpty || isCreating)
            }
            .padding(Theme.Space.lg)
        }
        .background(Palette.background)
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
