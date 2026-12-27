import MeshCore
import SwiftUI

/// Settings: identity, relay, reachability, blocked users, privacy, about.
struct SettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var appLock: AppLockManager

    /// Mirrors `MediaQuality.settingKey` so the checkmark updates immediately
    /// (settings writes do not publish through the store).
    @State private var mediaQuality: MediaQuality = .balanced
    @State private var appLockError: String?
    @State private var appLockBusy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.sm) {
                    NavigationLink(value: "identity") {
                        ProfileCard()
                    }
                    .buttonStyle(RowButtonStyle())

                    SettingsCard {
                        Button {
                            theme.showingAppearance = true
                        } label: {
                            SettingsRow(
                                icon: "paintpalette",
                                title: "Appearance",
                                value: theme.themeID.title
                            )
                        }
                        .buttonStyle(RowButtonStyle())
                        .accessibilityLabel("Appearance, \(theme.themeID.title) theme")
                    }
                    SettingsFooter(text: "Themes and chat backgrounds are saved on this device only.")

                    SettingsCard {
                        NavigationLink(value: "relay") {
                            SettingsRow(
                                icon: "antenna.radiowaves.left.and.right",
                                title: "Relay",
                                value: relayStateText,
                                valueColor: relayStateColor
                            )
                        }
                        .buttonStyle(RowButtonStyle())
                        SettingsDivider()
                        NavigationLink(value: "endpoints") {
                            SettingsRow(
                                icon: "dot.radiowaves.left.and.right",
                                title: "My reachability"
                            )
                        }
                        .buttonStyle(RowButtonStyle())
                        SettingsDivider()
                        NavigationLink(value: "devices") {
                            SettingsRow(
                                icon: "ipad.and.iphone",
                                title: "Linked devices",
                                value: store.accountDevices().filter { !$0.isPrimary }.isEmpty
                                    ? (identity.isLinkedDevice ? "Linked" : nil)
                                    : "\(store.accountDevices().filter { !$0.isPrimary }.count)"
                            )
                        }
                        .buttonStyle(RowButtonStyle())
                    }
                    SettingsFooter(text: "Relays store encrypted messages while you're offline. They can never read them.")

                    SettingsCard {
                        NavigationLink(value: "calls") {
                            SettingsRow(icon: "phone.connection", title: "Calls")
                        }
                        .buttonStyle(RowButtonStyle())
                        SettingsDivider()
                        NavigationLink(value: "blocked") {
                            SettingsRow(
                                icon: "hand.raised",
                                title: "Blocked users",
                                value: store.blocked.isEmpty ? nil : "\(store.blocked.count)"
                            )
                        }
                        .buttonStyle(RowButtonStyle())
                    }

                    SettingsSectionLabel(text: "Privacy & notifications")
                    SettingsCard {
                        SettingsToggleRow(
                            title: "Read receipts",
                            detail: "Send one sealed receipt when you open a thread.",
                            isOn: Binding(
                                get: { store.setting(SettingKey.readReceipts) != "0" },
                                set: { store.setSetting(SettingKey.readReceipts, $0 ? nil : "0") }
                            )
                        )
                        SettingsDivider()
                        SettingsToggleRow(
                            title: "Message previews",
                            detail: "A preview is encrypted end to end to this device; relays and Apple only see sealed bytes.",
                            isOn: Binding(
                                get: { store.setting(SettingKey.pushPreviews) != "0" },
                                set: { store.setSetting(SettingKey.pushPreviews, $0 ? nil : "0") }
                            )
                        )
                        SettingsDivider()
                        SettingsToggleRow(
                            title: "App lock",
                            detail: "Require Face ID or your device passcode to open Meshage. Content is also hidden in the app switcher.",
                            isOn: Binding(
                                get: { appLock.isEnabled },
                                set: { newValue in
                                    guard !appLockBusy else { return }
                                    appLockBusy = true
                                    Task { @MainActor in
                                        _ = await appLock.setEnabled(newValue)
                                        appLockBusy = false
                                        if let error = appLock.lastError { appLockError = error }
                                    }
                                }
                            )
                        )
                    }

                    SettingsSectionLabel(text: "Media quality")
                    SettingsCard {
                        ForEach(Array(MediaQuality.allCases.enumerated()), id: \.element.id) { index, quality in
                            if index > 0 { SettingsDivider() }
                            Button {
                                mediaQuality = quality
                                store.setSetting(MediaQuality.settingKey, quality.rawValue)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(quality.title)
                                            .font(.body)
                                            .foregroundStyle(Palette.textPrimary)
                                        Text(quality.detail)
                                            .font(.caption)
                                            .foregroundStyle(Palette.textSecondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer(minLength: 0)
                                    if mediaQuality == quality {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(Palette.accent)
                                    }
                                }
                                .padding(.horizontal, Theme.Space.md)
                                .padding(.vertical, Theme.Space.sm)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RowButtonStyle())
                            .accessibilityLabel("\(quality.title). \(quality.detail)")
                            .accessibilityAddTraits(mediaQuality == quality ? [.isSelected] : [])
                        }
                    }
                    SettingsFooter(text: "Photos and videos are compressed on this device before they are encrypted and sent. Full quality sends the originals and is slowest.")

                    SettingsSectionLabel(text: "Help & safety")
                    SettingsCard {
                        Link(destination: URL(string: "https://github.com/dagmar-lewis/meshage/blob/main/docs/privacy.md")!) {
                            SettingsRow(icon: "hand.raised", title: "Privacy policy")
                        }
                        .buttonStyle(RowButtonStyle())
                        SettingsDivider()
                        Link(destination: URL(string: "https://github.com/dagmar-lewis/meshage/issues")!) {
                            SettingsRow(icon: "questionmark.circle", title: "Support & feedback")
                        }
                        .buttonStyle(RowButtonStyle())
                    }
                    SettingsFooter(text: "Block or report someone from their profile → Safety. Meshage collects no data; relays only ever see encrypted messages and routing metadata.")

                    SettingsSectionLabel(text: "About")
                    SettingsCard {
                        HStack {
                            LabeledRow(label: "Keys", value: identity.usesSecureEnclave ? "Secure Enclave" : "Software keys")
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                        SettingsDivider()
                        HStack {
                            LabeledRow(label: "Version", value: appVersion)
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                        SettingsDivider()
                        HStack {
                            LabeledRow(label: "Protocol", value: "meshage v1")
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                    }
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Palette.background)
            .navigationTitle("Settings")
            .onAppear { mediaQuality = MediaQuality.current(from: store) }
            .alert(
                "App lock",
                isPresented: Binding(
                    get: { appLockError != nil },
                    set: { if !$0 { appLockError = nil } }
                )
            ) {
                Button("OK", role: .cancel) { appLockError = nil }
            } message: {
                Text(appLockError ?? "")
            }
            .navigationDestination(for: String.self) { value in
                switch value {
                case "identity": IdentitySettingsView()
                case "relay": RelaySettingsView()
                case "endpoints": EndpointsSettingsView()
                case "calls": CallSettingsView()
                case "blocked": BlockedUsersView()
                case "devices": LinkedDevicesView()
                default: EmptyView()
                }
            }
        }
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    private var relayStateText: String {
        switch messages.relayState {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .failed: return "Failed"
        case .idle: return "Not set"
        }
    }

    private var relayStateColor: Color {
        switch messages.relayState {
        case .connected: return Palette.accent
        case .connecting: return Palette.relayed
        case .failed: return Palette.unreachable
        case .idle: return Palette.textTertiary
        }
    }
}

// MARK: - Settings building blocks

private struct ProfileCard: View {
    @EnvironmentObject private var identity: IdentityManager

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            AvatarView(
                alias: identity.alias.isEmpty ? "?" : identity.alias,
                size: 54,
                seed: identity.accountRoutingID
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(identity.alias.isEmpty ? "Set your name" : identity.alias)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                FingerprintView(fingerprint: identity.displayFingerprint, compact: true)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: Theme.Space.xs)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.textTertiary.opacity(0.8))
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: Theme.Radius.card)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Your identity, \(identity.alias.isEmpty ? "no name set" : identity.alias)")
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: Theme.Radius.lg)
    }
}

struct SettingsRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var value: String? = nil
    var valueColor: Color = Palette.textSecondary

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            IconTile(systemImage: icon, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            Spacer(minLength: Theme.Space.sm)
            if let value {
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.textTertiary.opacity(0.8))
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .contentShape(Rectangle())
    }
}

struct SettingsToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: $isOn) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
            }
            .tint(Palette.accent)
            Text(detail)
                .font(.caption)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
    }
}

struct SettingsDivider: View {
    var body: some View {
        Hairline(inset: Theme.Space.md + 34 + Theme.Space.sm)
    }
}

struct SettingsSectionLabel: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.9)
            .foregroundStyle(Palette.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.top, Theme.Space.sm)
    }
}

struct SettingsFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.sm)
            .padding(.top, Theme.Space.xxs)
    }
}

/// Shared scroll container for Settings detail screens.
struct SettingsDetailScroll<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                content()
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.xs)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
    }
}

// MARK: - Identity

/// Identity detail — the trust surface.
struct IdentitySettingsView: View {
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var messages: MessageService
    @State private var copied = false
    @State private var confirmIdentityMove = false
    @State private var isRotatingIdentity = false
    @State private var isSharingProfile = false
    @State private var shareNote: String?

    var body: some View {
        SettingsDetailScroll {
            IdentityRibbon(fingerprint: identity.displayFingerprint, state: .verified)

            Button {
                UIPasteboard.general.string = identity.displayFingerprint
                copied = true
                Haptics.selection()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy fingerprint", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(SecondaryButtonStyle())

            SettingsFooter(text: "Compare this with your contacts, face to face. It uniquely identifies you and pins your encryption.")

            SettingsSectionLabel(text: "Display name")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                TextField("Name", text: Binding(
                    get: { identity.alias },
                    set: { identity.alias = $0 }
                ))
                .font(.body)
                .foregroundStyle(Palette.textPrimary)
                .padding(Theme.Space.sm)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)

            SettingsSectionLabel(text: "Bio")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                TextField("A short note about you", text: Binding(
                    get: { identity.bio },
                    set: { identity.bio = String($0.prefix(140)) }
                ), axis: .vertical)
                .lineLimit(2...4)
                .font(.body)
                .foregroundStyle(Palette.textPrimary)
                .padding(Theme.Space.sm)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                Text("\(identity.bio.count)/140")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Palette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)
            SettingsFooter(text: "Shown on your contact card and shared as an end-to-end encrypted profile update with contacts on this build. Cosmetic only — never used to verify identity.")

            Button {
                Task { await shareProfile() }
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "person.2.fill")
                    Text(isSharingProfile ? "Sharing…" : "Share profile with contacts")
                    if isSharingProfile { ProgressView() }
                }
            }
            .buttonStyle(SecondaryButtonStyle())
            .disabled(isSharingProfile || identity.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let shareNote {
                Text(shareNote)
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)
            }

            SettingsSectionLabel(text: "Storage")
            SettingsCard {
                HStack {
                    LabeledRow(
                        label: "Key storage",
                        value: identity.usesSecureEnclave ? "Secure Enclave (non-exportable)" : "Software keys (this device only)"
                    )
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
            }
            SettingsFooter(text: "If you lose this device, your identity is lost and contacts must add you again. Key backup is planned for a future release.")

            Button {
                confirmIdentityMove = true
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("Move to a new identity…")
                    if isRotatingIdentity {
                        ProgressView()
                    }
                }
            }
            .buttonStyle(SecondaryButtonStyle(tint: Palette.destructive))
            .disabled(isRotatingIdentity)
            .padding(.top, Theme.Space.sm)

            SettingsFooter(text: "Use this if this device was lost or reset, or you think your keys may be exposed. Contacts are told automatically.")
        }
        .navigationTitle("Identity")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Move to a new identity?",
            isPresented: $confirmIdentityMove,
            titleVisibility: .visible
        ) {
            Button("Move to a new identity", role: .destructive) {
                rotateIdentity()
            }
        } message: {
            Text("Your contacts will be told you moved to a new device and will be asked to verify your new safety number. Your message history moves with you on this device.")
        }
    }

    private func shareProfile() async {
        guard !isSharingProfile else { return }
        isSharingProfile = true
        defer { isSharingProfile = false }
        let count = await messages.publishProfile()
        shareNote = count == 0
            ? "No contacts to share with yet — add someone first."
            : "Shared with \(count) contact\(count == 1 ? "" : "s")."
        Haptics.selection()
    }

    private func rotateIdentity() {
        guard !isRotatingIdentity else { return }
        isRotatingIdentity = true
        Task { @MainActor in
            defer { isRotatingIdentity = false }
            try? await identity.createIdentity(alias: identity.alias)
            // The new identity needs its own relay registration/mailbox.
            messages.restartRelay()
        }
    }
}

// MARK: - Relay

/// Relay configuration (self-host friendly, PLAN §7; any-URL contract
/// PLAN-v5 §3): accepts whatever the operator has — bare host, IP:port, IPv6,
/// http(s)/ws(s) or no scheme — and stores one canonical base.
struct RelaySettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @State private var relayURL = ""
    @State private var backupText = ""
    @State private var confirmResetPin = false
    @State private var health: RelayHealthResult?
    @State private var isTesting = false
    @State private var showInvite = false

    var body: some View {
        SettingsDetailScroll {
            SettingsSectionLabel(text: "Relay URL")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                TextField("relay.example.com — or an IP, with or without https://", text: $relayURL, axis: .vertical)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(Theme.Mono.font(.footnote, weight: .medium))
                    .foregroundStyle(Palette.textPrimary)
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                if let normalized = RelayURL.normalize(relayURL), normalized.baseURL != relayURL.trimmingCharacters(in: .whitespaces) {
                    LabeledRow(label: "Will connect to", value: normalized.baseURL, monospacedValue: true)
                        .font(.footnote)
                        .padding(.horizontal, Theme.Space.xs)
                }
                Button("Save and connect") {
                    save()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!isValid)
                .padding(.top, Theme.Space.xxs)
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)

            footer

            SettingsSectionLabel(text: "Status")
            SettingsCard {
                HStack {
                    LabeledRow(label: "Status", value: relayStatusText)
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
                if case let .failed(reason) = messages.relayState {
                    SettingsDivider()
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                }
            }

            SettingsSectionLabel(text: "Backup relays")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                TextField("backup.example.com, one per line", text: $backupText, axis: .vertical)
                    .lineLimit(2...4)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(Theme.Mono.font(.footnote, weight: .medium))
                    .foregroundStyle(Palette.textPrimary)
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                if !invalidBackups.isEmpty {
                    Text("Not a valid relay address: \(invalidBackups.joined(separator: ", "))")
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                }
                Button("Save backup relays") {
                    saveBackups()
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!invalidBackups.isEmpty)
                .padding(.top, Theme.Space.xxs)
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)
            SettingsFooter(text: "Failover order: senders try the relays on your contact card (primary first, then these backups) and finally their own relay. Your device also connects and pulls from every backup relay, so mail sent there still arrives.")

            SettingsSectionLabel(text: "Health")
            SettingsCard {
                HStack {
                    LabeledRow(
                        label: "Health check",
                        value: health?.summary ?? "Not tested yet"
                    )
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
                SettingsDivider()
                Button {
                    testConnection()
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        if isTesting { ProgressView() }
                        Text(isTesting ? "Testing…" : "Test connection")
                    }
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(isTesting || savedRelayURL == nil)
                .padding(Theme.Space.sm)
            }
            SettingsFooter(text: "Asks the relay for its health endpoint: reachability, round-trip time and protocol version. Nothing about your identity is sent.")

            SettingsSectionLabel(text: "Invite someone")
            SettingsCard {
                Button {
                    showInvite = true
                } label: {
                    Label("Share this relay", systemImage: "qrcode")
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(savedRelayURL == nil)
                .padding(Theme.Space.sm)
            }
            SettingsFooter(text: "Show a QR code with this relay's address. A friend scans it from Add contact to join the same relay — no typing, no accounts.")

            relayIdentitySection
        }
        .navigationTitle("Relay")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            relayURL = store.setting("relay.url") ?? ""
            backupText = MessageService.backupRelayURLs(store: store).joined(separator: "\n")
        }
        .sheet(isPresented: $showInvite) {
            if let url = savedRelayURL {
                RelayInviteView(relayURL: url)
            }
        }
        .confirmationDialog(
            "Reset relay identity pin?",
            isPresented: $confirmResetPin,
            titleVisibility: .visible
        ) {
            Button("Reset pin and reconnect", role: .destructive) {
                messages.relayClient?.resetPinAndReconnect()
            }
        } message: {
            Text("If you trust the new relay key, reset the pin to connect again.")
        }
    }

    @ViewBuilder
    private var relayIdentitySection: some View {
        if let client = messages.relayClient {
            let pinned = client.pinnedRelay
            if client.halted || pinned != nil {
                SettingsSectionLabel(text: "Relay identity")
                SettingsCard {
                    if client.halted {
                        Label(
                            "This relay presented a different identity than the one pinned on first contact. Meshage stopped connecting.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                        .padding(Theme.Space.md)
                    }
                    if let pinned {
                        if client.halted { SettingsDivider() }
                        HStack {
                            LabeledRow(label: "Relay identity", value: pinned.displayFingerprint, monospacedValue: true)
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                        SettingsDivider()
                        Button(role: .destructive) {
                            confirmResetPin = true
                        } label: {
                            Label("Reset relay identity pin", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(SecondaryButtonStyle(tint: Palette.destructive))
                        .padding(Theme.Space.sm)
                    }
                }
                if pinned != nil {
                    SettingsFooter(text: "Meshage pins the relay's identity on first contact and refuses to reconnect if it changes. Reset only if you trust the new key.")
                }
            }
        }
    }

    private var isValid: Bool {
        let trimmed = relayURL.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true } // clearing is valid — disconnect
        return RelayURL.normalize(trimmed) != nil
    }

    /// The relay currently saved in settings (what Test / Invite operate on).
    private var savedRelayURL: String? {
        store.setting("relay.url").flatMap { RelayURL.normalize($0)?.baseURL }
    }

    private func testConnection() {
        guard let urlString = savedRelayURL, let url = URL(string: urlString) else { return }
        isTesting = true
        health = nil
        Task { @MainActor in
            let result = await RelayHealthProbe.probe(baseURL: url)
            health = result
            isTesting = false
            Haptics.selection()
        }
    }

    /// Entries typed in the backup text field, split on newlines/commas.
    private var parsedBackups: [String] {
        backupText
            .split(whereSeparator: { $0 == "\n" || $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var invalidBackups: [String] {
        parsedBackups.filter { RelayURL.normalize($0) == nil }
    }

    private func saveBackups() {
        let normalized = parsedBackups.compactMap { RelayURL.normalize($0)?.baseURL }
        let unique = normalized.reduce(into: [String]()) { acc, url in
            if !acc.contains(url) { acc.append(url) }
        }
        let data = (try? JSONEncoder().encode(unique)) ?? Data()
        store.setSetting(SettingKey.relayBackups, unique.isEmpty ? nil : String(data: data, encoding: .utf8))
        backupText = unique.joined(separator: "\n")
        messages.restartRelay()
        Haptics.selection()
    }

    private func save() {
        let trimmed = relayURL.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            store.setSetting("relay.url", nil)
            store.setSetting("relay.urlImplicit", nil)
        } else if let normalized = RelayURL.normalize(trimmed) {
            store.setSetting("relay.url", normalized.baseURL)
            store.setSetting("relay.urlImplicit", normalized.schemeExplicit ? nil : "1")
        }
        messages.restartRelay()
    }

    @ViewBuilder
    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            SettingsFooter(text: "Any relay running the one Docker image works — the developer's default, or your own on a VPS, home box, Tailscale address, or plain LAN IP. Type it however you have it; Meshage fills in https:// when you leave the scheme off. Messages ride it encrypted; the relay sees only who-sent-what metadata.")
            if RelayURL.normalize(relayURL)?.baseURL.hasPrefix("http://") == true {
                Label("Plain HTTP exposes message metadata (who talks to whom, sizes, timing) on the network — content stays encrypted. Prefer https:// or a Caddy/Funnel front end.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Palette.relayed)
                    .padding(.horizontal, Theme.Space.sm)
            }
        }
    }

    private var relayStatusText: String {
        switch messages.relayState {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .failed: return "Failed"
        case .idle: return "Not connected"
        }
    }
}

// MARK: - Reachability endpoints

/// Manual endpoint entries (tailnet/netbird/wireguard/public) — PLAN §3.
struct EndpointsSettingsView: View {
    @EnvironmentObject private var messages: MessageService
    @State private var endpoints: [Endpoint] = []
    @State private var newKind: EndpointKind = .tailnet
    @State private var newHost = ""
    @State private var newPort = String(ChatProtocol.defaultPort)
    @State private var publishConfirmation = false

    var body: some View {
        SettingsDetailScroll {
            SettingsSectionLabel(text: "Endpoints")
            SettingsCard {
                if endpoints.isEmpty {
                    Text("No endpoints yet. Add one below if you want people to reach you directly.")
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                        .padding(Theme.Space.md)
                } else {
                    ForEach(Array(endpoints.enumerated()), id: \.element.displayString) { index, endpoint in
                        if index > 0 { SettingsDivider() }
                        HStack(spacing: Theme.Space.sm) {
                            IconTile(systemImage: "dot.radiowaves.left.and.right", tint: Palette.accent, size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(endpoint.kind.label)
                                    .font(.body)
                                    .foregroundStyle(Palette.textPrimary)
                                Text("\(endpoint.host):\(endpoint.port)")
                                    .font(Theme.Mono.font(.footnote, weight: .medium))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: Theme.Space.xs)
                            Button {
                                endpoints.removeAll { $0 == endpoint }
                                save()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Palette.destructive)
                                    .frame(width: 34, height: 34)
                                    .background(Palette.unreachableSoft, in: Circle())
                            }
                            .accessibilityLabel("Remove \(endpoint.kind.label) endpoint")
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                    }
                }
            }
            SettingsFooter(text: "Add how your device can be reached directly: your Tailscale 100.x address or MagicDNS name, a NetBird IP, a WireGuard config IP, or a public IP with the port forwarded. Contacts receive these as connection hints with your card and through signed updates when they change.")

            SettingsSectionLabel(text: "Add endpoint")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Picker("Type", selection: $newKind) {
                    ForEach(EndpointKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .tint(Palette.accent)
                .padding(.horizontal, Theme.Space.xs)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))

                TextField("Host (IP or DNS name)", text: $newHost)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                TextField("Port", text: $newPort)
                    .keyboardType(.numberPad)
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                Button("Add") {
                    guard let port = Int(newPort), !newHost.isEmpty else { return }
                    endpoints.append(Endpoint(kind: newKind, host: newHost.trimmingCharacters(in: .whitespaces), port: port))
                    newHost = ""
                    save()
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(newHost.isEmpty)
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)

            Button {
                Task {
                    await messages.publishEndpoints(endpoints)
                    publishConfirmation = true
                }
            } label: {
                Label("Publish to contacts", systemImage: "paperplane.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.top, Theme.Space.xs)

            SettingsFooter(text: publishConfirmation
                ? "Sent through your relay, encrypted end-to-end for each contact."
                : "Push your current addresses to all contacts via the relay.")
        }
        .navigationTitle("My reachability")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load() }
    }

    private func load() {
        let raw = UserDefaults.standard.string(forKey: "identity.endpoints") ?? "[]"
        guard let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([Endpoint].self, from: data) else { return }
        endpoints = list
    }

    private func save() {
        let data = (try? JSONEncoder().encode(endpoints)) ?? Data()
        UserDefaults.standard.set(String(data: data, encoding: .utf8) ?? "[]", forKey: "identity.endpoints")
    }
}

// MARK: - Calls

/// Call network settings (M6 D4 → PLAN-v5 §6.5): the relay's welcome frame
/// delivers STUN/TURN automatically (TURN uses short-lived credentials minted
/// by the relay) — no hand-typed TURN fields anymore. The JSON override stays
/// as the power-user escape hatch.
struct CallSettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @State private var iceOverride = ""

    var body: some View {
        SettingsDetailScroll {
            SettingsSectionLabel(text: "Managed by your relay")
            SettingsCard {
                HStack {
                    LabeledRow(label: "STUN/TURN", value: iceSummary)
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
            }
            SettingsFooter(text: "Your relay advertises STUN/TURN for calls when it connects — including short-lived TURN credentials it mints just for you. Nothing to configure.")

            SettingsSectionLabel(text: "Advanced: ICE server override")
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                TextField(#"["stun:stun.example.com:3478"]"#, text: $iceOverride, axis: .vertical)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(Theme.Mono.font(.footnote, weight: .medium))
                    .padding(Theme.Space.sm)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                Button("Save override") {
                    let trimmed = iceOverride.trimmingCharacters(in: .whitespaces)
                    store.setSetting("call.iceServersJSON", trimmed.isEmpty ? nil : trimmed)
                }
                .buttonStyle(SecondaryButtonStyle())
                .padding(.top, Theme.Space.xxs)
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)

            SettingsFooter(text: "Overrides the relay's ICE servers with your own list of stun:/turn: URLs. Leave empty to use the relay's.")
        }
        .navigationTitle("Calls")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            iceOverride = store.setting("call.iceServersJSON") ?? ""
        }
        .onDisappear {
            let trimmed = iceOverride.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty, store.setting("call.iceServersJSON") != nil {
                store.setSetting("call.iceServersJSON", nil)
            }
        }
    }

    private var iceSummary: String {
        if let relayURL = store.setting("relay.url"), let url = URL(string: relayURL), let host = url.host {
            return "stun:\(host):3478 · turn (auto)"
        }
        return "From relay on connect"
    }
}

// MARK: - Blocked users

struct BlockedUsersView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService

    var body: some View {
        SettingsDetailScroll {
            if store.blocked.isEmpty {
                EmptyStateView(
                    icon: "hand.raised",
                    title: "Nobody is blocked",
                    detail: "Blocked contacts can't send messages or call you — and they can't tell."
                )
                .frame(minHeight: 360)
            } else {
                SettingsCard {
                    ForEach(Array(store.blocked.enumerated()), id: \.element.routingID) { index, contact in
                        if index > 0 { SettingsDivider() }
                        HStack(spacing: Theme.Space.sm) {
                            AvatarView(alias: contact.alias, size: 40, seed: contact.routingID)
                            Text(contact.displayName)
                                .font(.body)
                                .foregroundStyle(Palette.textPrimary)
                            Spacer(minLength: Theme.Space.xs)
                            Button("Unblock") {
                                messages.setBlocked(false, routingID: contact.routingID)
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                            .padding(.horizontal, Theme.Space.sm)
                            .padding(.vertical, 6)
                            .background(Palette.accentSoft, in: Capsule())
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.xs)
                    }
                }
            }
        }
        .navigationTitle("Blocked users")
        .navigationBarTitleDisplayMode(.inline)
    }
}
