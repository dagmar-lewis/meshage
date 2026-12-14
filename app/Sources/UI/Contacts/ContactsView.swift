import MeshCore
import SwiftUI

struct ContactsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @State private var showMyCard = false

    var body: some View {
        NavigationStack {
            Group {
                if store.contacts.isEmpty {
                    VStack {
                        EmptyStateView(
                            icon: "person.2",
                            title: "No contacts",
                            detail: "Scan someone's card, or show yours. Everything else — networks, relays — happens automatically after that."
                        )
                        NavigationLink(value: "add") {
                            Label("Add contact", systemImage: "qrcode.viewfinder")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Palette.accent)
                        }
                        .padding(.bottom, Theme.Space.xl)
                    }
                } else {
                    List {
                        ForEach(store.contacts, id: \.routingID) { contact in
                            NavigationLink(value: contact.routingID) {
                                HStack(spacing: Theme.Space.md) {
                                    AvatarView(alias: contact.alias)
                                    VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                                        Text(contact.alias)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(Palette.textPrimary)
                                        FingerprintView(fingerprint: contact.identity?.displayFingerprint ?? "", compact: true)
                                    }
                                    Spacer()
                                    ConnectionBadge(
                                        state: messages.reachability[contact.routingID]
                                            ?? (contact.endpoints.isEmpty ? .offline : .relayed)
                                    )
                                }
                                .padding(.vertical, Theme.Space.xxs)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    store.deleteContact(routingID: contact.routingID)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(Palette.background)
                }
            }
            .background(Palette.background)
            .navigationTitle("Contacts")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showMyCard = true
                    } label: {
                        Image(systemName: "qrcode")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: "add") {
                        Image(systemName: "plus")
                    }
                }
            }
            .navigationDestination(for: String.self) { value in
                switch value {
                case "add": AddContactView()
                default:
                    if store.contact(routingID: value) != nil {
                        ContactDetailView(routingID: value)
                    }
                }
            }
            .sheet(isPresented: $showMyCard) {
                NavigationStack {
                    MyCardView()
                }
            }
        }
    }
}

/// Contact detail: identity + endpoints + block action (App Store 1.2 MVP scope).
struct ContactDetailView: View {
    @EnvironmentObject private var store: ChatStore
    let routingID: String
    @EnvironmentObject private var messages: MessageService
    @State private var confirmBlock = false

    private var contact: Contact? {
        store.contact(routingID: routingID)
    }

    var body: some View {
        if let contact {
            content(contact)
        } else {
            EmptyStateView(icon: "person.slash", title: "Contact not found", detail: "This contact was removed.")
        }
    }

    private func content(_ contact: Contact) -> some View {
        List {
            Section("Identity") {
                HStack(spacing: Theme.Space.md) {
                    AvatarView(alias: contact.alias, size: 56)
                    VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                        Text(contact.alias)
                            .font(.title3.weight(.semibold))
                        FingerprintView(fingerprint: contact.identity?.displayFingerprint ?? "")
                    }
                }
                .padding(.vertical, Theme.Space.xs)
            }

            if !contact.endpoints.isEmpty {
                Section("Reachability hints") {
                    ForEach(contact.endpoints, id: \.displayString) { endpoint in
                        HStack {
                            Text(endpoint.kind.label)
                                .foregroundStyle(Palette.textPrimary)
                            Spacer()
                            Text("\(endpoint.host):\(endpoint.port)")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                    if let lastGood = contact.lastGood {
                        LabeledRow(label: "Last connected", value: "\(lastGood.kind.label) · \(lastGood.host)")
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    confirmBlock = true
                } label: {
                    Label(contact.isBlocked ? "Unblock" : "Block", systemImage: "hand.raised")
                }
            }
        }
        .background(Palette.background)
        .navigationTitle("Contact")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Block \(contact.alias)?",
            isPresented: $confirmBlock,
            titleVisibility: .visible
        ) {
            Button(contact.isBlocked ? "Unblock" : "Block", role: .destructive) {
                store.setBlocked(routingID: contact.routingID, blocked: !contact.isBlocked)
            }
        } message: {
            Text("Blocked contacts cannot reach you at all — no messages, no notifications.")
        }
    }
}

struct LabeledRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(Palette.textPrimary)
            Spacer()
            Text(value)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
