import SwiftUI

/// Create a fan-out group (M4): name it, pick contacts (creator included,
/// capped at `GroupLimits.maxMembers`). Every member receives the group state
/// sealed over their existing pairwise ratchet.
struct NewGroupView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    let onCreated: (String) -> Void

    @State private var name = ""
    @State private var selected = Set<String>()
    @State private var isCreating = false
    @State private var errorText: String?

    private var contacts: [Contact] {
        store.contacts.filter { !$0.isBlocked }
    }

    private var maxOthers: Int { GroupLimits.maxMembers - 1 }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canCreate: Bool {
        !trimmedName.isEmpty && !selected.isEmpty && !isCreating
    }

    var body: some View {
        List {
            Section {
                TextField("Group name", text: $name)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
                    .submitLabel(.done)
            } header: {
                Text("Name")
            }

            Section {
                if contacts.isEmpty {
                    Text("Add contacts first — a group is made of people you've already verified.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.textSecondary)
                } else {
                    ForEach(contacts, id: \.routingID) { contact in
                        Button {
                            toggle(contact.routingID)
                        } label: {
                            HStack(spacing: Theme.Space.md) {
                                AvatarView(alias: contact.displayName, size: 38, seed: contact.routingID)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(contact.displayName)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(Palette.textPrimary)
                                    FingerprintView(
                                        fingerprint: contact.identity?.displayFingerprint ?? "",
                                        compact: true
                                    )
                                }
                                Spacer(minLength: 0)
                                Image(systemName: selected.contains(contact.routingID) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selected.contains(contact.routingID) ? Palette.accent : Palette.textTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(contact.displayName)
                        .accessibilityAddTraits(selected.contains(contact.routingID) ? [.isSelected] : [])
                    }
                }
            } header: {
                Text("Members · \(selected.count + 1) of \(GroupLimits.maxMembers)")
            } footer: {
                Text("You're included. Each message is sealed separately to every member over your existing pairwise sessions — no shared group key to leak.")
            }

            if let errorText {
                Section {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Palette.unreachable)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .navigationTitle("New group")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isCreating {
                    ProgressView()
                } else {
                    Button("Create") { create() }
                        .font(.body.weight(.semibold))
                        .disabled(!canCreate)
                }
            }
        }
    }

    private func toggle(_ routingID: String) {
        if selected.contains(routingID) {
            selected.remove(routingID)
        } else if selected.count < maxOthers {
            selected.insert(routingID)
            Haptics.selection()
        }
    }

    private func create() {
        guard canCreate else { return }
        isCreating = true
        errorText = nil
        let groupName = trimmedName
        let ids = Array(selected)
        Task { @MainActor in
            defer { isCreating = false }
            if let convID = await messages.createGroup(name: groupName, memberRoutingIDs: ids) {
                Haptics.contactAdded()
                onCreated(convID)
            } else {
                errorText = "Couldn't create the group. Pick at least one contact and try again."
                Haptics.error()
            }
        }
    }
}
