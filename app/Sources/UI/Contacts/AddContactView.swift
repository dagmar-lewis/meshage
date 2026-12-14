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
        case error(String)
    }

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            Button {
                showScanner = true
            } label: {
                Label("Scan contact card", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.horizontal, Theme.Space.lg)

            Text("or paste a card payload")
                .font(.caption)
                .foregroundStyle(Palette.textTertiary)

            TextField("meshage://card?d=…", text: $pasteField)
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: .monospaced))
                .padding(Theme.Space.sm)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                .padding(.horizontal, Theme.Space.lg)
                .submitLabel(.done)
                .onSubmit(addPasted)

            Button("Add from paste", action: addPasted)
                .buttonStyle(SecondaryButtonStyle())
                .padding(.horizontal, Theme.Space.lg)
                .disabled(pasteField.trimmingCharacters(in: .whitespaces).isEmpty)

            Spacer()
        }
        .padding(.top, Theme.Space.xl)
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
                StatusBanner(status: status)
                    .padding(.top, Theme.Space.lg)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Theme.Motion.defaultSpring, value: status)
    }

    private func addPasted() {
        handle(pasteField.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func handle(_ raw: String) {
        do {
            switch try CardCodec.parse(raw) {
            case let .card(card):
                add(card)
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

    private func add(_ card: ContactCard) {
        if let contact = store.addContact(from: card) {
            status = .added(contact.alias)
            Haptics.contactAdded()
            // Short-link cards fetch endpoints later; publish ours right away.
            Task { await messages.publishEndpoints(myEndpoints()) }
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

struct StatusBanner: View {
    let status: AddContactView.Status

    var body: some View {
        switch status {
        case let .added(alias):
            Label("Added \(alias)", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, Theme.Space.lg)
                .padding(.vertical, Theme.Space.sm)
                .background(Palette.surface, in: Capsule())
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
        case let .error(text):
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.bubbleOutgoingText)
                .padding(.horizontal, Theme.Space.lg)
                .padding(.vertical, Theme.Space.sm)
                .background(Palette.unreachable, in: Capsule())
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
        }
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
