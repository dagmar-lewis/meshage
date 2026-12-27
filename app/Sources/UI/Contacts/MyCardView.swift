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
    @State private var publishing = false
    @State private var publishedLink: String?
    @State private var publishError: String?

    private var card: ContactCard {
        identity.contactCard(
            endpoints: myEndpoints(),
            relayURL: store.setting("relay.url"),
            tailscaleInvite: store.setting("identity.tailscaleInvite"),
            relayURLs: Self.backupRelays(from: store)
        )
    }

    /// Backup relays configured in Settings → Relay (JSON array setting).
    static func backupRelays(from store: ChatStore) -> [String] {
        guard let raw = store.setting(SettingKey.relayBackups),
              let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list
    }

    private var payload: String {
        (try? CardCodec.qrPayload(for: card)) ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Space.lg) {
                VStack(spacing: Theme.Space.sm) {
                    AvatarView(
                        alias: identity.alias.isEmpty ? "?" : identity.alias,
                        size: 88,
                        seed: identity.accountRoutingID
                    )
                    VStack(spacing: Theme.Space.xxs) {
                        Text(identity.alias.isEmpty ? "Your name" : identity.alias)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(Palette.textPrimary)
                        Text("Your card")
                            .font(.footnote)
                            .foregroundStyle(Palette.textSecondary)
                        let trimmedBio = identity.bio.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedBio.isEmpty {
                            Text(trimmedBio)
                                .font(.subheadline)
                                .foregroundStyle(Palette.textSecondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .padding(.top, 2)
                        }
                    }
                }
                .padding(.top, Theme.Space.sm)

                IdentityRibbon(fingerprint: identity.displayFingerprint, state: .verified)

                qrCard

                HStack(spacing: Theme.Space.xs) {
                    ShareLink(item: payload) {
                        Label("Share card", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityLabel("Share your contact card")

                    Button {
                        copyPayload()
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityLabel(copied ? "Card payload copied" : "Copy card payload")
                }

                if let publishedLink {
                    VStack(spacing: Theme.Space.xs) {
                        ShareLink(item: publishedLink) {
                            Label("Share card link", systemImage: "link")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        Text(publishedLink)
                            .font(.caption.monospaced())
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                } else {
                    Button {
                        Task { await publishCardLink() }
                    } label: {
                        Label(publishing ? "Publishing…" : "Publish share link", systemImage: "link")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(publishing)
                }
                if let publishError {
                    Text(publishError)
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                        .multilineTextAlignment(.center)
                }

                Label("Your identity is stored only on this device.", systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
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

    private var qrCard: some View {
        VStack(spacing: Theme.Space.md) {
            Group {
                if let qrImage {
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 236)
                        .padding(Theme.Space.sm)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
                } else {
                    ProgressView()
                        .frame(width: 200, height: 200)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.sm)

            Text("Friends scan this to add you. It carries your public key and how you can be reached — never any secret.")
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.xs)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity)
        .cardSurface(radius: Theme.Radius.card)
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
        UIPasteboard.general.string = payload
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
    }

    /// Publish the signed card to our relay (`PUT /card/:routingID`) so the
    /// QR payload can be replaced by a short link friends can tap. The relay
    /// stores only the public card JSON and serves it at /c/:routingID.
    @MainActor
    private func publishCardLink() async {
        guard !publishing else { return }
        publishError = nil
        guard let rawRelay = store.setting(SettingKey.relayURL),
              let base = RelayURL.normalize(rawRelay)?.baseURL,
              let url = URL(string: base)?.appendingPathComponent("card").appendingPathComponent(identity.accountRoutingID) else {
            publishError = "Set your relay in Settings first."
            return
        }
        publishing = true
        defer { publishing = false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let cardData = try encoder.encode(card)
            let sha = Hashing.sha256Hex(cardData)
            let sig = try identity.keystore.sign(Data("PUT-CARD:\(identity.accountRoutingID):\(sha)".utf8))
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(identity.bundle.base64, forHTTPHeaderField: "X-Chat-Sender")
            request.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-Chat-Sig")
            request.httpBody = cardData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw MeshCoreError.transportClosed
            }
            _ = data
            publishedLink = "\(base)/c/\(identity.accountRoutingID)"
        } catch {
            publishError = "Could not publish the card link. Check your relay and try again."
        }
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
