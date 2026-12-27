import MeshCore
import SwiftUI

/// Shareable relay invite: a QR carrying `meshage://relay?url=…` plus the
/// plain address. A friend scans it from Add contact to point their app at the
/// same relay — self-host onboarding without typing URLs.
struct RelayInviteView: View {
    @Environment(\.dismiss) private var dismiss
    let relayURL: String

    @State private var qrImage: UIImage?
    @State private var copied = false

    private var payload: String {
        CardCodec.relayInvitePayload(for: relayURL)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: Theme.Space.lg) {
                VStack(spacing: Theme.Space.xs) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Palette.accent)
                    Text("Join this relay")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Palette.textPrimary)
                    Text(relayURL)
                        .font(Theme.Mono.font(.footnote, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                .padding(.top, Theme.Space.lg)

                Group {
                    if let qrImage {
                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 240)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                            .padding(Theme.Space.xs)
                    } else {
                        ProgressView()
                            .frame(width: 180, height: 180)
                    }
                }
                .padding(Theme.Space.md)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                .shadow(color: .black.opacity(0.06), radius: 12, y: 4)

                Text("Your friend opens Add contact, scans this code, and their app switches to this relay. Messages stay end-to-end encrypted — the relay only stores ciphertext while someone is offline.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Space.lg)

                Button {
                    UIPasteboard.general.string = relayURL
                    copied = true
                    Haptics.selection()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy relay address", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(SecondaryButtonStyle())
                .padding(.horizontal, Theme.Space.lg)

                Spacer()
            }
            .padding(.horizontal, Theme.Space.md)
            .background(Palette.background)
            .navigationTitle("Relay invite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                let text = payload
                qrImage = await Task.detached(priority: .userInitiated) {
                    QRCodeGeneratorBridge.image(from: text)
                }.value
            }
        }
    }
}
