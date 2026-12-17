import MeshCore
import SwiftUI

/// Settings: identity, relay, reachability, blocked users, about.
struct SettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var messages: MessageService

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink(value: "identity") {
                        HStack(spacing: Theme.Space.md) {
                            AvatarView(alias: identity.alias.isEmpty ? "?" : identity.alias, size: 52)
                            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                                Text(identity.alias.isEmpty ? "Set your name" : identity.alias)
                                    .font(.body.weight(.medium))
                                FingerprintView(fingerprint: identity.displayFingerprint, compact: true)
                            }
                        }
                        .padding(.vertical, Theme.Space.xxs)
                    }
                }

                Section {
                    NavigationLink(value: "relay") {
                        HStack {
                            Label("Relay", systemImage: "antenna.radiowaves.left.and.right")
                                .foregroundStyle(Palette.textPrimary)
                            Spacer()
                            relayStateLabel
                        }
                    }
                    NavigationLink(value: "endpoints") {
                        HStack {
                            Label("My reachability", systemImage: "dot.radiowaves.left.and.right")
                                .foregroundStyle(Palette.textPrimary)
                        }
                    }
                } footer: {
                    Text("Relays store encrypted messages while you're offline. They can never read them.")
                }

                Section {
                    NavigationLink(value: "calls") {
                        HStack {
                            Label("Calls", systemImage: "phone.connection")
                                .foregroundStyle(Palette.textPrimary)
                        }
                    }
                    NavigationLink(value: "blocked") {
                        HStack {
                            Label("Blocked users", systemImage: "hand.raised")
                                .foregroundStyle(Palette.textPrimary)
                            Spacer()
                            if !store.blocked.isEmpty {
                                Text("\(store.blocked.count)")
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        }
                    }
                }

                Section("About") {
                    LabeledRow(label: "Keys", value: identity.usesSecureEnclave ? "Secure Enclave" : "Software keys")
                    LabeledRow(label: "Version", value: "0.1.0")
                    LabeledRow(label: "Protocol", value: "meshage v1")
                }
            }
            .background(Palette.background)
            .scrollContentBackground(.hidden)
            .navigationTitle("Settings")
            .navigationDestination(for: String.self) { value in
                switch value {
                case "identity": IdentitySettingsView()
                case "relay": RelaySettingsView()
                case "endpoints": EndpointsSettingsView()
                case "calls": CallSettingsView()
                case "blocked": BlockedUsersView()
                default: EmptyView()
                }
            }
        }
    }

    private var relayStateLabel: Text {
        switch messages.relayState {
        case .connected:
            return Text("Connected").foregroundStyle(Palette.accent)
        case .connecting:
            return Text("Connecting…").foregroundStyle(Palette.relayed)
        case let .failed(reason):
            return Text("Failed").foregroundStyle(Palette.unreachable)
        case .idle:
            return Text("Not set").foregroundStyle(Palette.textTertiary)
        }
    }
}

/// Identity detail — the trust surface.
struct IdentitySettingsView: View {
    @EnvironmentObject private var identity: IdentityManager
    @State private var copied = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("Your fingerprint")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.textSecondary)
                    Text(identity.displayFingerprint)
                        .font(.title3.weight(.medium).monospaced())
                        .foregroundStyle(Palette.textPrimary)
                    Text("Compare this with your contacts, face to face. It uniquely identifies you and pins your encryption.")
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                }
                .padding(.vertical, Theme.Space.xs)

                Button {
                    UIPasteboard.general.string = identity.displayFingerprint
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy fingerprint", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
            }

            Section("Display name") {
                TextField("Name", text: Binding(
                    get: { identity.alias },
                    set: { identity.alias = $0 }
                ))
            }

            Section {
                LabeledRow(
                    label: "Key storage",
                    value: identity.usesSecureEnclave ? "Secure Enclave (non-exportable)" : "Software keys (this device only)"
                )
            } footer: {
                Text("If you lose this device, your identity is lost and contacts must add you again. Key backup is planned for a future release.")
            }
        }
        .background(Palette.background)
        .scrollContentBackground(.hidden)
        .navigationTitle("Identity")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Relay configuration (self-host friendly, PLAN §7).
struct RelaySettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @State private var relayURL = ""

    var body: some View {
        List {
            Section {
                TextField("https://relay.example.com", text: $relayURL)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 14, design: .monospaced))
                Button("Save and connect") {
                    let trimmed = relayURL.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty {
                        store.setSetting("relay.url", nil)
                    } else {
                        store.setSetting("relay.url", trimmed)
                    }
                    messages.relayClient?.disconnect()
                    messages.relayClient = nil
                    messages.startRelay()
                }
                .disabled(!relayURLIsValid)
            } header: {
                Text("Relay URL")
            } footer: {
                Text("Any relay running the one Docker image works — the developer's default, or your own on a VPS or home box (see the self-host guide). Messages ride it encrypted; the relay sees only who-sent-what metadata.")
            }

            Section {
                LabeledRow(label: "Status", value: relayStatusText)
                if case let .failed(reason) = messages.relayState {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                }
            }
        }
        .background(Palette.background)
        .scrollContentBackground(.hidden)
        .navigationTitle("Relay")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            relayURL = store.setting("relay.url") ?? ""
        }
    }

    private var relayURLIsValid: Bool {
        relayURL.hasPrefix("https://") || relayURL.hasPrefix("http://")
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

/// Manual endpoint entries (tailnet/netbird/wireguard/public) — PLAN §3.
struct EndpointsSettingsView: View {
    @EnvironmentObject private var messages: MessageService
    @State private var endpoints: [Endpoint] = []
    @State private var newKind: EndpointKind = .tailnet
    @State private var newHost = ""
    @State private var newPort = String(ChatProtocol.defaultPort)
    @State private var publishConfirmation = false

    var body: some View {
        List {
            Section {
                ForEach(endpoints, id: \.displayString) { endpoint in
                    HStack {
                        Text(endpoint.kind.label)
                        Spacer()
                        Text("\(endpoint.host):\(endpoint.port)")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            endpoints.removeAll { $0 == endpoint }
                            save()
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                Text("Add how your device can be reached directly: your Tailscale 100.x address or MagicDNS name, a NetBird IP, a WireGuard config IP, or a public IP with the port forwarded. Contacts receive these as connection hints with your card and through signed updates when they change.")
            }

            Section("Add endpoint") {
                Picker("Type", selection: $newKind) {
                    ForEach(EndpointKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                TextField("Host (IP or DNS name)", text: $newHost)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("Port", text: $newPort)
                Button("Add") {
                    guard let port = Int(newPort), !newHost.isEmpty else { return }
                    endpoints.append(Endpoint(kind: newKind, host: newHost.trimmingCharacters(in: .whitespaces), port: port))
                    newHost = ""
                    save()
                }
                .disabled(newHost.isEmpty)
            }

            Section {
                Button {
                    Task {
                        await messages.publishEndpoints(endpoints)
                        publishConfirmation = true
                    }
                } label: {
                    Label("Publish to contacts", systemImage: "paperplane")
                }
            } footer: {
                Text(publishConfirmation
                    ? "Sent through your relay, encrypted end-to-end for each contact."
                    : "Push your current addresses to all contacts via the relay.")
            }
        }
        .background(Palette.background)
        .scrollContentBackground(.hidden)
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

/// Call network settings (M6 D4): STUN derives from your relay by default;
/// TURN is optional and only needed when both callers sit behind hard NATs.
struct CallSettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @State private var turnURL = ""
    @State private var turnUsername = ""
    @State private var turnPassword = ""

    var body: some View {
        List {
            Section {
                LabeledRow(label: "STUN", value: stunSummary)
            } header: {
                Text("STUN (automatic)")
            } footer: {
                Text("Derived from your relay host (port 3478) — the self-host stack ships a STUN/TURN server. Works with no configuration for direct and overlay networks.")
            }

            Section {
                TextField("turn:relay.example.com:3478", text: $turnURL)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 14, design: .monospaced))
                TextField("Username", text: $turnUsername)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 14, design: .monospaced))
                SecureField("Password", text: $turnPassword)
                    .font(.system(size: 14, design: .monospaced))
                Button("Save") {
                    let url = turnURL.trimmingCharacters(in: .whitespaces)
                    let user = turnUsername.trimmingCharacters(in: .whitespaces)
                    store.setSetting("call.turnURL", url.isEmpty ? nil : url)
                    store.setSetting("call.turnUsername", user.isEmpty ? nil : user)
                    store.setSetting("call.turnCredential", turnPassword.isEmpty ? nil : turnPassword)
                }
            } header: {
                Text("TURN relay (optional)")
            } footer: {
                Text("Only needed when both sides are behind restrictive NATs and no direct path exists. Values come from your relay operator (see the self-host guide). Calls are end-to-end encrypted; a TURN relay only ever sees encrypted media.")
            }
        }
        .background(Palette.background)
        .scrollContentBackground(.hidden)
        .navigationTitle("Calls")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            turnURL = store.setting("call.turnURL") ?? ""
            turnUsername = store.setting("call.turnUsername") ?? ""
            turnPassword = store.setting("call.turnCredential") ?? ""
        }
    }

    private var stunSummary: String {
        if let relayURL = store.setting("relay.url"), let url = URL(string: relayURL), let host = url.host {
            return "stun:\(host):3478"
        }
        return "Direct connections only"
    }
}

struct BlockedUsersView: View {
    @EnvironmentObject private var store: ChatStore

    var body: some View {
        List {
            if store.blocked.isEmpty {
                Text("Nobody is blocked.")
                    .foregroundStyle(Palette.textSecondary)
            } else {
                ForEach(store.blocked, id: \.routingID) { contact in
                    HStack {
                        AvatarView(alias: contact.alias, size: 36)
                        Text(contact.alias)
                        Spacer()
                        Button("Unblock") {
                            store.setBlocked(routingID: contact.routingID, blocked: false)
                        }
                        .font(.subheadline.weight(.medium))
                    }
                }
            }
        }
        .background(Palette.background)
        .scrollContentBackground(.hidden)
        .navigationTitle("Blocked users")
        .navigationBarTitleDisplayMode(.inline)
    }
}
