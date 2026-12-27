import MeshCore
import SwiftUI
import UIKit

// MARK: - Settings → Linked devices (primary + companion)

/// Manage the account's devices. On the primary: show linked devices, start a
/// pairing (QR + invite payload) and revoke devices. On a linked device: show
/// the account binding and offer "Unlink this device".
struct LinkedDevicesView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var identity: IdentityManager

    @State private var showLinkSheet = false
    @State private var revokeTarget: AccountDevice?
    @State private var confirmUnlink = false
    @State private var refreshTick = 0

    private var devices: [AccountDevice] {
        _ = refreshTick
        return store.accountDevices()
    }

    var body: some View {
        List {
            if identity.isLinkedDevice {
                linkedDeviceSections
            } else {
                primarySections
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .navigationTitle("Linked devices")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLinkSheet, onDismiss: {
            messages.cancelDeviceLinkInvite()
            refreshTick += 1
        }) {
            DeviceLinkInviteView()
        }
        .confirmationDialog(
            "Remove \(revokeTarget?.label ?? "this device")?",
            isPresented: Binding(
                get: { revokeTarget != nil },
                set: { if !$0 { revokeTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: revokeTarget
        ) { device in
            Button("Remove device", role: .destructive) {
                revokeTarget = nil
                Task { @MainActor in
                    await messages.revokeDevice(device)
                    refreshTick += 1
                }
            }
            Button("Cancel", role: .cancel) { revokeTarget = nil }
        } message: { device in
            Text("\(device.label) will be signed out and contacts will stop sending it copies. Your other devices keep working.")
        }
        .confirmationDialog(
            "Unlink this device?",
            isPresented: $confirmUnlink,
            titleVisibility: .visible
        ) {
            Button("Unlink this device", role: .destructive) {
                Task { @MainActor in await messages.unlinkThisDevice() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the account, contacts and messages from this device and returns it to onboarding. Your primary device and contacts are not affected.")
        }
    }

    // MARK: Primary

    @ViewBuilder
    private var primarySections: some View {
        Section {
            HStack(spacing: Theme.Space.md) {
                AvatarView(alias: identity.alias.isEmpty ? "?" : identity.alias, size: 40, seed: identity.accountRoutingID)
                VStack(alignment: .leading, spacing: 2) {
                    Text(identity.alias.isEmpty ? "This device" : identity.alias)
                        .font(.body.weight(.medium))
                        .foregroundStyle(Palette.textPrimary)
                    Text("Primary device · this device")
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
        } header: {
            Text("This device")
        } footer: {
            Text("The primary device holds your account identity and authorizes linked devices. Calls ring on the primary device.")
        }

        Section {
            let linked = devices.filter { !$0.isPrimary }
            if linked.isEmpty {
                Text("No linked devices yet.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
            } else {
                ForEach(linked) { device in
                    HStack(spacing: Theme.Space.md) {
                        IconTile(systemImage: "ipad.and.iphone", tint: Palette.accent, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.label)
                                .font(.body.weight(.medium))
                                .foregroundStyle(Palette.textPrimary)
                            if let delegation = device.delegation {
                                FingerprintView(fingerprint: delegation.deviceBundle?.displayFingerprint ?? "", compact: true)
                            }
                        }
                        Spacer(minLength: 0)
                        Button(role: .destructive) {
                            revokeTarget = device
                        } label: {
                            Text("Remove")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Button {
                showLinkSheet = true
            } label: {
                Label("Link a device", systemImage: "plus.app")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Palette.accent)
            }
        } header: {
            Text("Linked devices")
        } footer: {
            Text("A linked device gets its own keys, authorized by this device. New messages are sealed to every device you use and stay in sync both ways. History from before linking stays on the device that had it.")
        }
    }

    // MARK: Linked device

    @ViewBuilder
    private var linkedDeviceSections: some View {
        Section {
            HStack(spacing: Theme.Space.md) {
                AvatarView(alias: identity.alias.isEmpty ? "?" : identity.alias, size: 40, seed: identity.accountRoutingID)
                VStack(alignment: .leading, spacing: 2) {
                    Text(identity.alias.isEmpty ? "Account" : identity.alias)
                        .font(.body.weight(.medium))
                        .foregroundStyle(Palette.textPrimary)
                    Text("Linked device · \(identity.ownDelegation?.label ?? "this device")")
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            HStack {
                Text("Account fingerprint")
                    .foregroundStyle(Palette.textPrimary)
                Spacer()
                FingerprintView(fingerprint: identity.accountBundle.displayFingerprint, compact: true)
            }
        } header: {
            Text("Account")
        } footer: {
            Text("This device is authorized by your primary device. Messages you send are sealed to your contacts' devices and to your own other devices.")
        }

        Section {
            Button(role: .destructive) {
                confirmUnlink = true
            } label: {
                Label("Unlink this device", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } footer: {
            Text("Removes the account, contacts and messages from this device only.")
        }
    }
}

// MARK: - Primary: show pairing QR

/// Primary side of linking: pick a label for the new device, then show the
/// one-time pairing QR (and copyable invite payload).
struct DeviceLinkInviteView: View {
    @EnvironmentObject private var messages: MessageService
    @Environment(\.dismiss) private var dismiss

    @State private var label = ""
    @State private var invite: DeviceLinkInvite?
    @State private var qrImage: UIImage?
    @State private var copied = false

    private var defaultLabel: String {
        let name = UIDevice.current.name
        return name.isEmpty || name == "iPhone" || name == "iPad" ? "New device" : name
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    if let invite, let qrImage {
                        VStack(spacing: Theme.Space.xs) {
                            Text("Scan on your new device")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(Palette.textPrimary)
                            Text("Open Meshage on the new device → “Link to an existing device”, then scan this code.")
                                .font(.footnote)
                                .foregroundStyle(Palette.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.top, Theme.Space.md)

                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 260)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                            .padding(Theme.Space.xs)
                            .padding(Theme.Space.md)
                            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                            .shadow(color: .black.opacity(0.06), radius: 12, y: 4)

                        Label("Waiting for the new device…", systemImage: "hourglass")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Palette.relayed)

                        Button {
                            UIPasteboard.general.string = invite.encodedPayload()
                            copied = true
                            Haptics.selection()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                        } label: {
                            Label(copied ? "Copied" : "Copy invite payload", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .padding(.horizontal, Theme.Space.lg)

                        Text("This code works once and expires in 10 minutes. You'll be asked to approve the device after it scans.")
                            .font(.footnote)
                            .foregroundStyle(Palette.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Space.lg)
                    } else {
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            Text("Device name")
                                .font(.caption.weight(.semibold))
                                .tracking(0.8)
                                .textCase(.uppercase)
                                .foregroundStyle(Palette.textTertiary)
                            TextField("e.g. Alice's iPad", text: $label)
                                .textFieldStyle(.plain)
                                .font(.body)
                                .foregroundStyle(Palette.textPrimary)
                                .padding(Theme.Space.sm)
                                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                        }
                        .padding(Theme.Space.md)
                        .cardSurface(radius: Theme.Radius.card)
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.top, Theme.Space.lg)

                        Button {
                            generate()
                        } label: {
                            Label("Show pairing code", systemImage: "qrcode")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .padding(.horizontal, Theme.Space.lg)
                    }
                }
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Theme.Space.xl)
            }
            .background(Palette.background)
            .navigationTitle("Link a device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if label.isEmpty { label = defaultLabel }
            }
        }
    }

    private func generate() {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let created = messages.createDeviceLinkInvite(label: trimmed.isEmpty ? "Linked device" : trimmed) else { return }
        invite = created
        let payload = created.encodedPayload()
        Task {
            qrImage = await Task.detached(priority: .userInitiated) {
                QRCodeGeneratorBridge.image(from: payload)
            }.value
        }
        Haptics.selection()
    }
}

// MARK: - New device: scan/paste invite and request linking

/// New device side: scan the primary's pairing QR (or paste the invite), send
/// a link request and wait for approval on the primary. The app switches to
/// the account as soon as the primary's `welcome` arrives.
struct LinkDeviceView: View {
    @EnvironmentObject private var messages: MessageService
    @Environment(\.dismiss) private var dismiss

    @State private var deviceName = ""
    @State private var pasteField = ""
    @State private var showScanner = false
    @State private var isSubmitting = false
    @State private var waiting = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    if waiting {
                        waitingPanel
                    } else {
                        introPanel
                        namePanel
                        scanPanel
                        pastePanel
                        if let errorText {
                            Label(errorText, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(Palette.unreachable)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, Theme.Space.lg)
                        }
                    }
                }
                .padding(Theme.Space.md)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(Palette.background)
            .navigationTitle("Link this device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") {
                        if waiting { messages.cancelOutgoingDeviceLink() }
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerView { scanned in
                    showScanner = false
                    submit(raw: scanned)
                }
                .ignoresSafeArea()
            }
            .onAppear {
                if deviceName.isEmpty { deviceName = UIDevice.current.name }
            }
        }
    }

    private var introPanel: some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: "ipad.and.iphone")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(Palette.accent)
            Text("Link to your existing account")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
            Text("On your other device open Settings → Linked devices → Link a device and show its pairing code. This device keeps its own keys and is authorized by your primary device.")
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, Theme.Space.md)
    }

    private var namePanel: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Name this device")
                .font(.caption.weight(.semibold))
                .tracking(0.8)
                .textCase(.uppercase)
                .foregroundStyle(Palette.textTertiary)
            TextField("e.g. Alice's iPad", text: $deviceName)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(Palette.textPrimary)
                .padding(Theme.Space.sm)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        }
        .padding(Theme.Space.md)
        .cardSurface(radius: Theme.Radius.card)
    }

    private var scanPanel: some View {
        Button {
            showScanner = true
        } label: {
            VStack(spacing: Theme.Space.sm) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(Palette.accent)
                Text("Scan pairing code")
                    .font(.headline)
                    .foregroundStyle(Palette.textPrimary)
                Text("Point the camera at the QR on your other device.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.xl)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Palette.accent.opacity(0.35), style: StrokeStyle(lineWidth: 1.25, dash: [7, 5]))
            )
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
    }

    private var pastePanel: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Or paste the invite")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
            TextField("meshage://link?d=…", text: $pasteField, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.plain)
                .font(Theme.Mono.font(.footnote, weight: .medium))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(Theme.Space.sm)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
            Button {
                submit(raw: pasteField)
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    if isSubmitting { ProgressView() }
                    Text(isSubmitting ? "Sending…" : "Send link request")
                }
            }
            .buttonStyle(SecondaryButtonStyle())
            .disabled(isSubmitting || pasteField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(Theme.Space.md)
        .cardSurface(radius: Theme.Radius.card)
    }

    private var waitingPanel: some View {
        VStack(spacing: Theme.Space.md) {
            ProgressView()
                .scaleEffect(1.2)
                .padding(.top, Theme.Space.xxl)
            Text("Waiting for approval")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
            Text("Approve “\(deviceName)” on your other device. This screen continues automatically once it's linked.")
                .font(.subheadline)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.lg)
            Button("Cancel") {
                messages.cancelOutgoingDeviceLink()
                waiting = false
            }
            .buttonStyle(SecondaryButtonStyle(tint: Palette.textSecondary))
            .padding(.horizontal, Theme.Space.xl)
            .padding(.top, Theme.Space.sm)
        }
    }

    private func submit(raw: String) {
        guard let invite = DeviceLinkInvite.parse(raw) else {
            errorText = "That doesn't look like a Meshage pairing code."
            Haptics.error()
            return
        }
        guard !isSubmitting else { return }
        isSubmitting = true
        errorText = nil
        let label = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            let ok = await messages.submitDeviceLinkRequest(invite: invite, label: label.isEmpty ? "Linked device" : label)
            isSubmitting = false
            if ok {
                waiting = true
                Haptics.selection()
            } else {
                errorText = "Couldn't reach the relay. Check your connection and scan the code again."
                Haptics.error()
            }
        }
    }
}
