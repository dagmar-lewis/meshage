import MeshCore
import SwiftUI

/// My contact card: the QR anyone scans to add me (PLAN §2). The QR encodes
/// identity + endpoints + relay — connection hints, not identity.
struct MyCardView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var identity: IdentityManager
    @Environment(\.dismiss) private var dismiss

    @State private var qrImage: UIImage?
    @State private var copied = false

    private var card: ContactCard {
        identity.contactCard(
            endpoints: myEndpoints(),
            relayURL: store.setting("relay.url"),
            tailscaleInvite: store.setting("identity.tailscaleInvite")
        )
    }

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            VStack(spacing: Theme.Space.md) {
                AvatarView(alias: identity.alias.isEmpty ? "?" : identity.alias, size: 72)
                VStack(spacing: Theme.Space.xxs) {
                    Text(identity.alias.isEmpty ? "Your name" : identity.alias)
                        .font(.title2.weight(.bold))
                    FingerprintView(fingerprint: identity.displayFingerprint)
                }
            }
            .padding(.top, Theme.Space.xl)

            Group {
                if let qrImage {
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 280)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                        .padding(Theme.Space.xs)
                } else {
                    ProgressView()
                        .frame(width: 200, height: 200)
                }
            }
            .padding(Theme.Space.md)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .shadow(color: .black.opacity(0.06), radius: 12, y: 4)

            Text("Friends scan this to add you. It carries your public key and how you can be reached — never any secret.")
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.xl)

            Button {
                copyPayload()
            } label: {
                Label(copied ? "Copied" : "Copy card payload", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(.horizontal, Theme.Space.lg)

            Spacer()
        }
        .background(Palette.background)
        .navigationTitle("My card")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { dismiss() }
            }
        }
        .task { await generateQR() }
    }

    private func generateQR() async {
        do {
            let payload = try CardCodec.qrPayload(for: card)
            qrImage = await Task.detached(priority: .userInitiated) {
                QRCodeGeneratorBridge.image(from: payload)
            }.value
        } catch {
            qrImage = nil
        }
    }

    private func copyPayload() {
        UIPasteboard.general.string = (try? CardCodec.qrPayload(for: card)) ?? ""
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
    }

    private func myEndpoints() -> [Endpoint] {
        let raw = UserDefaults.standard.string(forKey: "identity.endpoints") ?? "[]"
        guard let data = raw.data(using: .utf8),
              let endpoints = try? JSONDecoder().decode([Endpoint].self, from: data) else { return [] }
        return endpoints
    }
}

/// CIFilter QR generation behind a tiny bridge for testability.
enum QRCodeGeneratorBridge {
    static func image(from payload: String, scale: CGFloat = 8) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
