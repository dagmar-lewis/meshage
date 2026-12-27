import MeshCore
import SwiftUI

struct ContactsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @State private var path: [String] = []
    @State private var showMyCard = false

    @State private var verifyTarget: ContactTarget?
    @State private var renameTarget: ContactTarget?
    @State private var renameText = ""
    @State private var confirmTarget: ContactConfirmation?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.contacts.isEmpty && store.blocked.isEmpty {
                    emptyContacts
                } else {
                    contactsList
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
                    .accessibilityLabel("My card")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        path.append("add")
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add contact")
                }
            }
            .navigationDestination(for: String.self) { value in
                switch value {
                case "add": AddContactView()
                default:
                    if store.contact(routingID: value) != nil {
                        ProfileView(routingID: value)
                    }
                }
            }
            .sheet(isPresented: $showMyCard) {
                NavigationStack {
                    MyCardView()
                }
            }
            .sheet(item: $verifyTarget) { target in
                VerifyView(routingID: target.routingID)
            }
            .alert("Rename contact", isPresented: renamePresented, presenting: renameTarget) { target in
                TextField("Name", text: $renameText)
                Button("Save") {
                    store.renameContact(routingID: target.routingID, to: renameText)
                }
                Button("Reset to card name") {
                    store.renameContact(routingID: target.routingID, to: nil)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Only you see this name. Reset to go back to the name on their card.")
            }
            .confirmationDialog(
                confirmationTitle,
                isPresented: confirmationPresented,
                titleVisibility: .visible,
                presenting: confirmTarget
            ) { confirmation in
                switch confirmation {
                case let .block(target):
                    Button("Block", role: .destructive) {
                        messages.setBlocked(true, routingID: target.routingID)
                    }
                case let .delete(target):
                    Button("Delete contact", role: .destructive) {
                        store.deleteContact(routingID: target.routingID)
                    }
                }
            } message: { confirmation in
                switch confirmation {
                case .block:
                    Text("Blocked contacts cannot reach you at all — no messages, no notifications.")
                case .delete:
                    Text("This removes the contact and the conversation on this device. They keep their copy.")
                }
            }
        }
    }

    // MARK: Empty

    private var emptyContacts: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Theme.Space.xl)
            EmptyStateView(
                icon: "person.2.fill",
                title: "No contacts yet",
                detail: "Scan someone's card, or show yours. Everything else — networks, relays — happens automatically after that."
            )
            Button {
                path.append("add")
            } label: {
                Label("Add a contact", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.horizontal, Theme.Space.xl)
            .padding(.bottom, Theme.Space.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: List

    private var contactsList: some View {
        List {
            if !store.contacts.isEmpty {
                Section {
                    ForEach(store.contacts, id: \.routingID) { contact in
                        Button {
                            path.append(contact.routingID)
                        } label: {
                            ContactRow(contact: contact)
                        }
                        .buttonStyle(RowButtonStyle())
                        .listRowInsets(EdgeInsets(top: 0, leading: Theme.Space.md, bottom: 0, trailing: Theme.Space.md))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.deleteContact(routingID: contact.routingID)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button {
                                verifyTarget = ContactTarget(routingID: contact.routingID, name: contact.displayName)
                            } label: {
                                Label("Verify safety number", systemImage: "checkmark.seal")
                            }
                            Button {
                                renameText = contact.customAlias ?? contact.alias
                                renameTarget = ContactTarget(routingID: contact.routingID, name: contact.displayName)
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                confirmTarget = .block(ContactTarget(routingID: contact.routingID, name: contact.displayName))
                            } label: {
                                Label("Block", systemImage: "hand.raised")
                            }
                            Button(role: .destructive) {
                                confirmTarget = .delete(ContactTarget(routingID: contact.routingID, name: contact.displayName))
                            } label: {
                                Label("Delete contact", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            if !store.blocked.isEmpty {
                Section {
                    ForEach(store.blocked, id: \.routingID) { contact in
                        HStack(spacing: Theme.Space.md) {
                            AvatarView(alias: contact.alias, size: 40, seed: contact.routingID)
                            Text(contact.displayName)
                                .font(.body.weight(.medium))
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
                        .padding(.vertical, Theme.Space.xs)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                } header: {
                    listHeader("Blocked")
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .contentMargins(.top, Theme.Space.xxs, for: .scrollContent)
    }

    private func listHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.9)
            .foregroundStyle(Palette.textTertiary)
            .textCase(nil)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.top, Theme.Space.xs)
    }

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )
    }

    private var confirmationPresented: Binding<Bool> {
        Binding(
            get: { confirmTarget != nil },
            set: { if !$0 { confirmTarget = nil } }
        )
    }

    private var confirmationTitle: String {
        switch confirmTarget {
        case let .block(target): return "Block \(target.name)?"
        case let .delete(target): return "Delete \(target.name)?"
        case nil: return ""
        }
    }
}

/// One person in the contacts list: avatar, name + verification state,
/// fingerprint as a quiet second line.
private struct ContactRow: View {
    let contact: Contact

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            AvatarView(alias: contact.alias, size: 48, seed: contact.routingID)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(contact.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    if contact.verifiedAt > 0 {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.footnote)
                            .foregroundStyle(Palette.accent)
                            .accessibilityLabel("Verified in person")
                    }
                }
                FingerprintView(fingerprint: contact.identity?.displayFingerprint ?? "", compact: true)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Theme.Space.sm)
        .overlay(alignment: .bottom) {
            Hairline(inset: 48 + Theme.Space.md)
        }
        .contentShape(Rectangle())
    }
}

/// Row action target: the routing ID plus the name to show in dialogs.
private struct ContactTarget: Identifiable {
    let routingID: String
    let name: String
    var id: String { routingID }
}

private enum ContactConfirmation {
    case block(ContactTarget)
    case delete(ContactTarget)
}
