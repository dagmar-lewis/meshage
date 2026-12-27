import MeshCore
import SwiftUI

/// Per-chat settings reached from the profile opened in a thread (or from
/// Contacts). Mirrors the conventions of leading messengers: notifications and
/// mute durations first, then chat behaviour, contact naming, and the
/// device-local destructive action.
struct ChatSettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var theme: ThemeManager

    let conversationID: String
    /// Called after the local history is cleared: from a thread this pops all
    /// the way back to it; from Contacts it just closes this screen.
    var onCleared: (() -> Void)? = nil

    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmClear = false

    private var conversation: Conversation? {
        store.conversation(id: conversationID)
    }

    private var contact: Contact? {
        conversation.flatMap { store.contact(routingID: $0.peerRoutingID) }
    }

    var body: some View {
        Group {
            if let conversation {
                content(conversation)
            } else {
                EmptyStateView(
                    icon: "gearshape",
                    title: "Chat not found",
                    detail: "This conversation no longer exists."
                )
                .background(Palette.background)
            }
        }
        .navigationTitle("Chat settings")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ProfileTabBarHiding())
    }

    // MARK: Content

    private func content(_ conversation: Conversation) -> some View {
        let contact = self.contact
        return SettingsDetailScroll {
            header(conversation, contact: contact)

            SettingsSectionLabel(text: "Notifications")
            SettingsCard {
                ChatSettingMenuRow(
                    icon: conversation.isMuted ? "bell.slash" : "bell",
                    title: "Mute notifications",
                    value: Self.muteValue(until: conversation.mutedUntil)
                ) {
                    muteMenu(conversation)
                }
            }
            SettingsFooter(text: "Muted chats still receive messages; alerts and badges stay quiet until the mute ends or you unmute.")

            SettingsSectionLabel(text: "Chat")
            SettingsCard {
                SettingsToggleRow(
                    title: "Pin to top",
                    detail: "Keep this chat above the rest in Chats.",
                    isOn: Binding(
                        get: { conversation.isPinned },
                        set: { pinned in
                            store.setPinned(convID: conversation.id, pinned: pinned)
                            Haptics.selection()
                        }
                    )
                )
                SettingsDivider()
                ChatSettingMenuRow(
                    icon: "timer",
                    title: "Disappearing messages",
                    value: Self.disappearTitle(seconds: conversation.disappearSeconds)
                ) {
                    disappearMenu(conversation)
                }
                SettingsDivider()
                Button {
                    theme.showingAppearance = true
                } label: {
                    SettingsRow(
                        icon: "paintpalette",
                        title: "Theme & wallpaper",
                        value: theme.themeID.title
                    )
                }
                .buttonStyle(RowButtonStyle())
                .accessibilityLabel("Theme and wallpaper, \(theme.themeID.title), \(theme.backgroundKind.title) background")
            }
            SettingsFooter(text: "Disappearing messages are agreed with this contact and apply on both devices; changing the timer adds a notice to the chat. Themes and wallpapers are device-wide and never leave this device.")

            SettingsSectionLabel(text: "Contact")
            SettingsCard {
                Button {
                    renameText = contact?.customAlias ?? contact?.alias ?? ""
                    showRename = true
                } label: {
                    SettingsRow(
                        icon: "pencil",
                        title: "Rename contact",
                        value: contact?.customAlias ?? "Card name"
                    )
                }
                .buttonStyle(RowButtonStyle())
                .disabled(contact == nil)
            }
            SettingsFooter(text: "Only you see this name on this device. Reset it to go back to the name shared on their card.")

            SettingsSectionLabel(text: "Data")
            SettingsCard {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    HStack(spacing: Theme.Space.sm) {
                        IconTile(systemImage: "trash", tint: Palette.destructive, size: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Clear chat")
                                .font(.body)
                                .foregroundStyle(Palette.destructive)
                            Text("Remove messages, media and call history on this device")
                                .font(.caption)
                                .foregroundStyle(Palette.textSecondary)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: Theme.Space.sm)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Palette.textTertiary.opacity(0.8))
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowButtonStyle())
                .accessibilityLabel("Clear chat on this device")
            }
            SettingsFooter(text: "Clearing removes this chat's history here only. \(contact?.displayName ?? "Your contact") keeps their copy, and the secure session stays intact.")
        }
        .background(Palette.background)
        .alert("Rename contact", isPresented: $showRename) {
            TextField("Name", text: $renameText)
            Button("Save") {
                guard let contact else { return }
                store.renameContact(routingID: contact.routingID, to: renameText)
                Haptics.selection()
            }
            Button("Reset to card name") {
                guard let contact else { return }
                store.renameContact(routingID: contact.routingID, to: nil)
                Haptics.selection()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only you see this name. Reset to go back to the name on their card.")
        }
        .confirmationDialog(
            "Clear this chat from this device?",
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button("Clear chat", role: .destructive) {
                store.clearMessages(convID: conversationID)
                store.setDraft(convID: conversationID, draft: nil)
                Haptics.selection()
                onCleared?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Messages, media, reactions and call history are removed here only. \(contact?.displayName ?? "Your contact") keeps their copy, and the chat stays connected.")
        }
    }

    // MARK: Sections

    private func header(_ conversation: Conversation, contact: Contact?) -> some View {
        SettingsCard {
            HStack(spacing: Theme.Space.md) {
                AvatarView(
                    alias: contact?.alias ?? conversation.title,
                    size: 46,
                    seed: contact?.routingID ?? conversation.peerRoutingID
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(contact?.displayName ?? conversation.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    Text("Private chat · end-to-end encrypted")
                        .font(.caption)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Space.sm)
                HStack(spacing: Theme.Space.xs) {
                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                            .accessibilityLabel("Pinned")
                    }
                    if conversation.isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Palette.textTertiary)
                            .accessibilityLabel("Muted")
                    }
                    if conversation.disappearSeconds > 0 {
                        Image(systemName: "timer")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Palette.textSecondary)
                            .accessibilityLabel("Disappearing messages on")
                    }
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
        }
    }

    @ViewBuilder
    private func muteMenu(_ conversation: Conversation) -> some View {
        if conversation.isMuted {
            Button(role: .destructive) {
                store.setMuted(convID: conversation.id, until: 0)
                Haptics.selection()
            } label: {
                Label("Unmute", systemImage: "bell")
            }
            Divider()
        }
        ForEach(ChatMuteOption.allCases) { option in
            Button {
                store.setMuted(convID: conversation.id, until: option.deadline())
                Haptics.selection()
            } label: {
                if option == .always && Self.isMutedForever(conversation.mutedUntil) {
                    Label(option.title, systemImage: "checkmark")
                } else {
                    Text(option.title)
                }
            }
        }
    }

    @ViewBuilder
    private func disappearMenu(_ conversation: Conversation) -> some View {
        ForEach(Self.disappearingOptions) { option in
            Button {
                Haptics.selection()
                Task { await messages.setDisappearing(convID: conversation.id, seconds: option.seconds) }
            } label: {
                if conversation.disappearSeconds == option.seconds {
                    Label(option.title, systemImage: "checkmark")
                } else {
                    Text(option.title)
                }
            }
        }
    }

    // MARK: Formatting

    static let disappearingOptions: [ChatDisappearOption] = [
        ChatDisappearOption(title: "Off", seconds: 0),
        ChatDisappearOption(title: "1 hour", seconds: 3600),
        ChatDisappearOption(title: "1 day", seconds: 86_400),
        ChatDisappearOption(title: "7 days", seconds: 604_800),
    ]

    static func disappearTitle(seconds: Int) -> String {
        disappearingOptions.first(where: { $0.seconds == seconds })?.title ?? (seconds > 0 ? "On" : "Off")
    }

    static func isMutedForever(_ until: Double) -> Bool {
        until >= Conversation.mutedForever - 60
    }

    /// Human-readable mute state: "Off", "Always", or the local deadline.
    static func muteValue(until: Double, now: Date = Date()) -> String {
        guard until > now.timeIntervalSince1970 else { return "Off" }
        if isMutedForever(until) { return "Always" }
        let deadline = Date(timeIntervalSince1970: until)
        if Calendar.current.isDate(deadline, inSameDayAs: now) {
            return "Until \(deadline.formatted(date: .omitted, time: .shortened))"
        }
        return "Until \(deadline.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
    }
}

// MARK: - Models & pieces

enum ChatMuteOption: String, CaseIterable, Identifiable {
    case hour
    case eightHours
    case day
    case week
    case always

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hour: return "1 hour"
        case .eightHours: return "8 hours"
        case .day: return "1 day"
        case .week: return "1 week"
        case .always: return "Always"
        }
    }

    /// Unix deadline for a mute started at `now`; matches `mutedForever` for
    /// the open-ended option.
    func deadline(from now: Date = Date()) -> Double {
        switch self {
        case .hour: return now.timeIntervalSince1970 + 3600
        case .eightHours: return now.timeIntervalSince1970 + 8 * 3600
        case .day: return now.timeIntervalSince1970 + 86_400
        case .week: return now.timeIntervalSince1970 + 604_800
        case .always: return Conversation.mutedForever
        }
    }
}

struct ChatDisappearOption: Identifiable {
    let title: String
    let seconds: Int
    var id: Int { seconds }
}

/// Settings card row that opens a menu, keeping the trailing value visible
/// (mute duration, disappearing interval) like a navigation row.
private struct ChatSettingMenuRow<MenuContent: View>: View {
    let icon: String
    let title: String
    let value: String
    @ViewBuilder var menuContent: () -> MenuContent

    var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: Theme.Space.sm) {
                IconTile(systemImage: icon, size: 34)
                Text(title)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
                Spacer(minLength: Theme.Space.sm)
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(title), \(value)")
        .accessibilityHint("Opens options")
    }
}
