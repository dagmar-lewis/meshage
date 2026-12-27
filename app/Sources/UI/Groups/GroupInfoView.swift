import SwiftUI

/// Group details: member list, rename, leave. Shown as a sheet from the chat
/// header for group threads.
struct GroupInfoView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var identity: IdentityManager
    @Environment(\.dismiss) private var dismiss

    let conversationID: String
    @State private var name = ""
    @State private var loadedNameFor: String?
    @State private var isSavingName = false
    @State private var confirmLeave = false

    private var conversation: Conversation? {
        store.conversation(id: conversationID)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let conversation {
                    content(conversation)
                } else {
                    EmptyStateView(
                        icon: "person.3",
                        title: "Group not found",
                        detail: "You're no longer a member of this group."
                    )
                }
            }
            .background(Palette.background)
            .navigationTitle("Group info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            if let conversation, loadedNameFor != conversation.id {
                name = conversation.title
                loadedNameFor = conversation.id
            }
        }
    }

    private func content(_ conversation: Conversation) -> some View {
        List {
            Section {
                HStack(spacing: Theme.Space.md) {
                    AvatarView(
                        alias: conversation.title,
                        size: 56,
                        seed: conversation.groupID ?? conversation.id
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(conversation.title)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Palette.textPrimary)
                        Text("\(conversation.groupMembers.count) member\(conversation.groupMembers.count == 1 ? "" : "s") · Fan-out E2E")
                            .font(.footnote)
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
                .padding(.vertical, Theme.Space.xs)
            }

            Section {
                ForEach(orderedMembers(conversation)) { member in
                    HStack(spacing: Theme.Space.md) {
                        AvatarView(alias: member.alias, size: 36, seed: member.routingID)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(member.routingID == identity.accountRoutingID ? "\(member.alias) (you)" : member.alias)
                                .font(.body.weight(.medium))
                                .foregroundStyle(Palette.textPrimary)
                            if let fp = member.identity?.displayFingerprint {
                                FingerprintView(fingerprint: fp, compact: true)
                            }
                        }
                    }
                }
            } header: {
                Text("Members")
            } footer: {
                Text("Every message is sealed to each member's device separately. Removing someone takes effect the next time the group state is updated.")
            }

            Section {
                TextField("Group name", text: $name)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
                Button {
                    saveName(conversation)
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        if isSavingName { ProgressView() }
                        Text("Rename group")
                    }
                }
                .disabled(!canRename(conversation) || isSavingName)
            } header: {
                Text("Name")
            }

            Section {
                Button(role: .destructive) {
                    confirmLeave = true
                } label: {
                    Label("Leave group", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } footer: {
                Text("Leaving removes this group and its messages from this device. Other members keep their copies.")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .confirmationDialog(
            "Leave “\(conversation.title)”?",
            isPresented: $confirmLeave,
            titleVisibility: .visible
        ) {
            Button("Leave group", role: .destructive) {
                messages.leaveGroup(convID: conversation.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the group and its history from this device only.")
        }
    }

    private func orderedMembers(_ conversation: Conversation) -> [GroupMember] {
        let members = conversation.groupMembers
        let me = members.filter { $0.routingID == identity.accountRoutingID }
        let others = members.filter { $0.routingID != identity.accountRoutingID }.sorted {
            $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending
        }
        return me + others
    }

    private func canRename(_ conversation: Conversation) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != conversation.title
    }

    private func saveName(_ conversation: Conversation) {
        guard canRename(conversation), !isSavingName else { return }
        isSavingName = true
        let newName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { isSavingName = false }
            await messages.renameGroup(convID: conversation.id, name: newName)
            Haptics.selection()
        }
    }
}
