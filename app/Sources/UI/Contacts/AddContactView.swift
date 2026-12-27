import AVFoundation
import MeshCore
import SwiftUI

/// Add a contact: scan their card QR (identity bootstrap, transport-independent
/// per PLAN §2) or paste a card payload / short link.
struct AddContactView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @Environment(\.dismiss) private var dismiss

    @State private var showScanner = false
    @State private var pasteField = ""
    @State private var status: Status?

    enum Status: Equatable {
        case added(String)
        case notice(String)
        case error(String)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Space.lg) {
                scanPanel

                HStack(spacing: Theme.Space.sm) {
                    Hairline()
                    Text("or")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.textTertiary)
                    Hairline()
                }

                pastePanel

                Label(
                    "Cards carry a public key and how to reach you — never a secret.",
                    systemImage: "lock.fill"
                )
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.lg)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.sm)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        .navigationTitle("Add contact")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showScanner, onDismiss: { status = nil }) {
            QRScannerView { scanned in
                handle(scanned)
                showScanner = false
            }
            .ignoresSafeArea()
        }
        .overlay(alignment: .top) {
            if let status {
                Group {
                    switch status {
                    case let .added(alias):
                        StatusToast(kind: .success("Added \(alias)"))
                    case let .notice(text):
                        StatusToast(kind: .success(text))
                    case let .error(text):
                        StatusToast(kind: .error(text))
                    }
                }
                .padding(.top, Theme.Space.sm)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Theme.Motion.defaultSpring, value: status)
    }

    private var scanPanel: some View {
        Button {
            showScanner = true
        } label: {
            VStack(spacing: Theme.Space.sm) {
                ZStack {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(Palette.accentSoft)
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 42, weight: .regular))
                        .foregroundStyle(Palette.accent)
                }
                .frame(width: 92, height: 92)

                Text("Scan their card")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                Text("Point your camera at the QR code on their My card screen.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)

                Text("Open scanner")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.xs)
                    .background(Palette.accentSoft, in: Capsule())
                    .padding(.top, Theme.Space.xxs)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.xl)
            .padding(.horizontal, Theme.Space.md)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Palette.accent.opacity(0.35), style: StrokeStyle(lineWidth: 1.25, dash: [7, 5]))
            )
            .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Scan contact card. Opens the camera.")
        .accessibilityAddTraits(.isButton)
    }

    private var pastePanel: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Paste a card")
                .font(.headline)
                .foregroundStyle(Palette.textPrimary)
            Text("If someone sent you their card as text or a link — or a relay invite — paste it here.")
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
            TextField("meshage://card?d=… or meshage://relay?url=…", text: $pasteField, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.plain)
                .font(Theme.Mono.font(.footnote, weight: .medium))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(Theme.Space.sm)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                .submitLabel(.done)
                .onSubmit(addPasted)
                .padding(.top, Theme.Space.xxs)
            Button("Add from paste", action: addPasted)
                .buttonStyle(SecondaryButtonStyle())
                .disabled(pasteField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .padding(.top, Theme.Space.xxs)
        }
        .padding(Theme.Space.md)
        .cardSurface(radius: Theme.Radius.card)
    }

    private func addPasted() {
        handle(pasteField.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func handle(_ raw: String) {
        do {
            switch try CardCodec.parse(raw) {
            case let .card(card):
                add(card)
            case let .relayInvite(url):
                setRelay(url)
            case let .link(url):
                Task {
                    do {
                        let card = try await CardCodec.fetch(url)
                        add(card)
                    } catch {
                        status = .error("Couldn't fetch the card link.")
                    }
                }
            }
        } catch {
            status = .error("That doesn't look like a contact card.")
            Haptics.error()
        }
    }

    /// Relay invite scanned/pasted: switch this device to the inviter's relay.
    private func setRelay(_ url: URL) {
        let raw = url.absoluteString
        guard let normalized = RelayURL.normalize(raw) else {
            status = .error("That relay address doesn't look valid.")
            Haptics.error()
            return
        }
        store.setSetting(SettingKey.relayURL, normalized.baseURL)
        store.setSetting(SettingKey.relayURLImplicit, normalized.schemeExplicit ? nil : "1")
        messages.restartRelay()
        status = .notice("Relay set to \(URL(string: normalized.baseURL)?.host ?? normalized.baseURL)")
        Haptics.contactAdded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { dismiss() }
    }

    private func add(_ card: ContactCard) {
        if let contact = store.addContact(from: card) {
            status = .added(contact.alias)
            Haptics.contactAdded()
            // Short-link cards fetch endpoints later; publish ours right away.
            Task {
                await messages.publishEndpoints(myEndpoints())
                await messages.syncContactsToOwnDevices()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { dismiss() }
        } else {
            status = .error("Card was valid but couldn't be saved.")
            Haptics.error()
        }
    }

    private func myEndpoints() -> [Endpoint] {
        // Own endpoints come from settings (tailnet/netbird/wireguard entries).
        let raw = UserDefaults.standard.string(forKey: "identity.endpoints") ?? "[]"
        guard let data = raw.data(using: .utf8),
              let endpoints = try? JSONDecoder().decode([Endpoint].self, from: data) else { return [] }
        return endpoints
    }
}

/// AVCaptureMetadataOutput wrapper — QR scanning without third-party deps.
struct QRScannerView: UIViewControllerRepresentable {
    let onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        ScannerViewController(onScanned: onScanned)
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        let onScanned: (String) -> Void
        private let session = AVCaptureSession()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var delivered = false

        init(onScanned: @escaping (String) -> Void) {
            self.onScanned = onScanned
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) {
            fatalError("not supported")
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                showUnavailable()
                return
            }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            DispatchQueue.global(qos: .userInitiated).async {
                self.session.startRunning()
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            DispatchQueue.global(qos: .userInitiated).async {
                if self.session.isRunning { self.session.stopRunning() }
            }
        }

        private func showUnavailable() {
            let label = UILabel()
            label.text = "Camera unavailable — use paste instead"
            label.textColor = .white
            label.textAlignment = .center
            label.frame = view.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(label)
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !delivered else { return }
            guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  object.type == .qr,
                  let value = object.stringValue else { return }
            delivered = true
            onScanned(value)
        }
    }
}
