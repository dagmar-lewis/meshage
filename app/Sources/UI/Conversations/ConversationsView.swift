import SwiftUI

/// Conversation list — where am I, who can I talk to, what's new.
/// Rows read like every modern messenger (avatar, preview, time, unread);
/// connection state never nags in the rows — it lives in one slim banner and
/// a plain-language route sheet.
struct ConversationsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var app: AppEnvironment
    /// Navigation stack path — driven by taps on the list AND by notification
    /// tap-through (`app.pendingConversationID`).
    @State private var path: [String] = []
    @State private var query = ""
    /// The conversation awaiting delete confirmation (nil = no dialog).
    @State private var pendingDelete: Conversation?
    @State private var showConnectionSheet = false
    /// Full-text hits across local message history for the current query.
    @State private var searchHits: [Message] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if isEmptyList {
                    emptyConversations
                } else {
                    conversationList
                }
            }
            .background(Palette.background)
            .navigationTitle("Chats")
            .navigationDestination(for: String.self) { value in
                if value == "add-contact" {
                    AddContactView()
                } else if value == "new-group" {
                    NewGroupView { convID in
                        path = [convID]
                    }
                } else if value == "requests" {
                    RequestsView()
                } else if store.conversation(id: value) != nil {
                    ChatView(conversationID: value)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            path.append("new-group")
                        } label: {
                            Label("New group", systemImage: "person.3.fill")
                        }
                        Button {
                            path.append("add-contact")
                        } label: {
                            Label("Add contact", systemImage: "qrcode.viewfinder")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New group or add contact")
                }
            }
            .onChange(of: query) { _, _ in refreshSearchHits() }
            .onAppear { openPendingConversation() }
            .onChange(of: app.pendingConversationID) { _, _ in openPendingConversation() }
            .sheet(isPresented: $showConnectionSheet) {
                ConnectionSheet()
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(Theme.Radius.sheet)
            }
            .confirmationDialog(
                "Delete this chat from this device?",
                isPresented: deleteDialogShown,
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { conv in
                Button("Delete", role: .destructive) {
                    store.clearMessages(convID: conv.id)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Messages are removed here only.")
            }
        }
    }

    private var isEmptyList: Bool {
        store.conversations.isEmpty && store.pendingRequests.isEmpty
    }

    private var emptyConversations: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Theme.Space.xl)
            EmptyStateView(
                icon: "bubble.left.and.bubble.right.fill",
                title: "No conversations yet",
                detail: "Add a contact by scanning their card — then chat directly over your shared network, or through a relay when you're apart."
            )
            NavigationLink(value: "add-contact") {
                Label("Add a contact", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.horizontal, Theme.Space.xl)
            .padding(.bottom, Theme.Space.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var conversationList: some View {
        VStack(spacing: 0) {
            searchBar
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.xs)

            List {
                if messages.relayState != .connected && messages.relayState != .idle {
                    ConnectionBanner(state: messages.relayState) {
                        showConnectionSheet = true
                    }
                    .listRowInsets(EdgeInsets(top: Theme.Space.xxs, leading: Theme.Space.md, bottom: 0, trailing: Theme.Space.md))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

            if hasQuery && visibleConversations.isEmpty && searchHits.isEmpty {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "No matches",
                    detail: "No conversations or messages match “\(trimmedQuery)”."
                )
                .fixedSize(horizontal: false, vertical: true)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                if !hasQuery && !store.pendingRequests.isEmpty {
                    Button {
                        path.append("requests")
                    } label: {
                        MessageRequestsRow(
                            senderCount: requestSenderCount,
                            messageCount: store.pendingRequests.count
                        )
                    }
                    .buttonStyle(RowButtonStyle())
                    .listRowInsets(EdgeInsets(top: 4, leading: Theme.Space.md, bottom: 4, trailing: Theme.Space.md))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                if !visibleConversations.isEmpty {
                    Section {
                        ForEach(visibleConversations) { conv in
                            Button {
                                path.append(conv.id)
                            } label: {
                                ConversationRow(
                                    conversation: conv,
                                    contact: store.contact(routingID: conv.peerRoutingID),
                                    lastMessage: store.messagesByConv[conv.id]?.last,
                                    isTyping: !conv.isGroup && messages.typingFrom.contains(conv.peerRoutingID),
                                    groupSenderName: groupSenderName(for: conv)
                                )
                                .padding(.horizontal, Theme.Space.md)
                                .padding(.vertical, Theme.Space.xs + 2)
                                .overlay(alignment: .bottom) {
                                    Hairline(inset: 52 + Theme.Space.md + Theme.Space.md)
                                }
                            }
                            .buttonStyle(RowButtonStyle())
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDelete = conv
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    store.setPinned(convID: conv.id, pinned: !conv.isPinned)
                                    Haptics.selection()
                                } label: {
                                    Label(
                                        conv.isPinned ? "Unpin" : "Pin",
                                        systemImage: conv.isPinned ? "pin.slash" : "pin"
                                    )
                                }
                                .tint(Palette.accent)
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                Button {
                                    store.setMuted(convID: conv.id, until: conv.isMuted ? 0 : Conversation.mutedForever)
                                    Haptics.selection()
                                } label: {
                                    Label(
                                        conv.isMuted ? "Unmute" : "Mute",
                                        systemImage: conv.isMuted ? "bell" : "bell.slash"
                                    )
                                }
                                .tint(Palette.accent)
                            }
                        }
                    }
                }

                if hasQuery && !searchHits.isEmpty {
                    Section {
                        ForEach(searchHits, id: \.id) { hit in
                            Button {
                                path.append(hit.conv)
                            } label: {
                                MessageSearchRow(
                                    hit: hit,
                                    conversation: store.conversation(id: hit.conv),
                                    senderName: searchSenderName(for: hit),
                                    query: trimmedQuery
                                )
                            }
                            .buttonStyle(RowButtonStyle())
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                    } header: {
                        Text("Messages")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.textTertiary)
                            .textCase(.uppercase)
                    }
                }
            }
        }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Palette.background)
            .contentMargins(.top, Theme.Space.xxs, for: .scrollContent)
        }
    }

    private var searchBar: some View {
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
            TextField("Search chats", text: $query)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(Palette.textPrimary)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(Palette.textTertiary)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, 10)
        .glassSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.bubble, style: .continuous))
    }

    private var deleteDialogShown: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasQuery: Bool { !trimmedQuery.isEmpty }

    private var requestSenderCount: Int {
        Set(store.pendingRequests.map(\.senderRoutingID)).count
    }

    /// Pinned first, then newest activity; ties keep the store's order.
    private var orderedConversations: [Conversation] {
        store.conversations
            .enumerated()
            .sorted { lhs, rhs in
                if lhs.element.isPinned != rhs.element.isPinned {
                    return lhs.element.isPinned
                }
                if lhs.element.lastMessageAt != rhs.element.lastMessageAt {
                    return lhs.element.lastMessageAt > rhs.element.lastMessageAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private var visibleConversations: [Conversation] {
        let ordered = orderedConversations
        guard hasQuery else { return ordered }
        return ordered.filter(matchesQuery)
    }

    private func matchesQuery(_ conversation: Conversation) -> Bool {
        let needle = trimmedQuery
        if conversation.title.localizedStandardContains(needle) { return true }
        if let contact = store.contact(routingID: conversation.peerRoutingID),
           contact.displayName.localizedStandardContains(needle) {
            return true
        }
        if conversation.isGroup,
           conversation.groupMembers.contains(where: { $0.alias.localizedStandardContains(needle) }) {
            return true
        }
        if let draft = conversation.draft, draft.localizedStandardContains(needle) { return true }
        if let last = store.messagesByConv[conversation.id]?.last {
            if let text = last.text, text.localizedStandardContains(needle) { return true }
            if let name = last.attachmentMeta?.name, name.localizedStandardContains(needle) { return true }
        }
        return false
    }

    /// Sender label for the last message of a group thread (nil for 1:1).
    private func groupSenderName(for conversation: Conversation) -> String? {
        guard conversation.isGroup, let last = store.messagesByConv[conversation.id]?.last,
              !last.isOutgoing else { return nil }
        return store.memberAlias(routingID: last.senderRoutingID, in: conversation)
    }

    private func searchSenderName(for hit: Message) -> String {
        if hit.isOutgoing { return "You" }
        guard let conv = store.conversation(id: hit.conv) else { return "" }
        if conv.isGroup { return store.memberAlias(routingID: hit.senderRoutingID, in: conv) }
        return store.contact(routingID: hit.senderRoutingID)?.displayName ?? ""
    }

    private func refreshSearchHits() {
        searchHits = hasQuery ? store.searchMessages(query: trimmedQuery, limit: 30) : []
    }

    /// A notification tap asked for a thread: push it once, onto a clean path.
    private func openPendingConversation() {
        guard let id = app.pendingConversationID else { return }
        app.pendingConversationID = nil
        guard store.conversation(id: id) != nil else { return }
        path = [id]
    }
}

/// Entry point to message requests: same silhouette as a conversation row so it
/// sits in the list without shouting.
private struct MessageRequestsRow: View {
    let senderCount: Int
    let messageCount: Int

    private var subtitle: String {
        if messageCount == 1 { return "1 message from someone outside your contacts" }
        if senderCount == 1 { return "1 person outside your contacts" }
        return "\(senderCount) people outside your contacts"
    }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            IconTile(systemImage: "person.crop.circle.badge.questionmark", tint: Palette.accent, size: 48)

            VStack(alignment: .leading, spacing: 2) {
                Text("Message requests")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
            }

            Spacer(minLength: Theme.Space.sm)

            Text("\(senderCount)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Palette.onAccent)
                .padding(.horizontal, Theme.Space.xs + 2)
                .padding(.vertical, 3)
                .background(Palette.accent, in: Capsule())
        }
        .padding(.vertical, Theme.Space.xxs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Message requests, \(subtitle)")
    }
}

/// One slim, truthful banner: only appears when the relay is down or dialing.
/// Tap for the plain-language route sheet.
struct ConnectionBanner: View {
    let state: RelayConnectionState
    var onTap: (() -> Void)? = nil

    private var content: (text: String, color: Color, icon: String)? {
        switch state {
        case .connected, .idle:
            return nil // nothing to say — say nothing
        case .connecting:
            return ("Connecting to your relay…", Palette.relayed, "antenna.radiowaves.left.and.right")
        case let .failed(reason):
            let label = reason.contains("reconnect") ? reason : "Can't reach your relay"
            return (label, Palette.unreachable, "exclamationmark.triangle.fill")
        }
    }

    var body: some View {
        if let content {
            Button {
                onTap?()
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: content.icon)
                        .font(.footnote.weight(.semibold))
                    Text(content.text)
                        .font(.footnote.weight(.medium))
                    Spacer(minLength: Theme.Space.xs)
                    if onTap != nil {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .opacity(0.7)
                    }
                }
                .foregroundStyle(content.color)
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.xs + 2)
                .background(content.color.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                        .strokeBorder(content.color.opacity(0.18), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .disabled(onTap == nil)
            .accessibilityHint(onTap != nil ? "Shows how messages are being delivered" : "")
        }
    }
}

struct ConversationRow: View {
    let conversation: Conversation
    let contact: Contact?
    let lastMessage: Message?
    let isTyping: Bool
    var groupSenderName: String? = nil

    private var displayName: String {
        conversation.isGroup ? conversation.title : (contact?.displayName ?? conversation.title)
    }

    private var avatarSeed: String {
        conversation.isGroup ? (conversation.groupID ?? conversation.id) : conversation.peerRoutingID
    }

    private var emptyPreviewText: String {
        conversation.isGroup ? "\(conversation.groupMembers.count) members" : "Say hello"
    }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            AvatarView(alias: displayName, size: 52, seed: avatarSeed)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xxs) {
                    Text(displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Palette.textTertiary)
                            .accessibilityHidden(true)
                    }
                    if conversation.isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Palette.textTertiary)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: Theme.Space.xs)
                    if let time = timestamp {
                        Text(time)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(timestampColor)
                    }
                }
                HStack(alignment: .center, spacing: Theme.Space.xs) {
                    Group {
                        if isTyping {
                            Text("typing…")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Palette.accent)
                        } else if let draft = draftText {
                            Text("Draft: ").foregroundStyle(Palette.accent) + Text(draft)
                        } else if let preview {
                            previewLine(preview)
                        } else {
                            Text(emptyPreviewText)
                                .foregroundStyle(Palette.textTertiary)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if conversation.unreadCount > 0 {
                        Text(conversation.unreadCount > 99 ? "99+" : "\(conversation.unreadCount)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(unreadBadgeColor == Palette.textTertiary ? Palette.surface : Palette.onAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(unreadBadgeColor, in: Capsule())
                            .accessibilityLabel("\(conversation.unreadCount) unread")
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var timestampColor: Color {
        conversation.unreadCount > 0 && !conversation.isMuted ? Palette.accent : Palette.textTertiary
    }

    private var unreadBadgeColor: Color {
        conversation.isMuted ? Palette.textTertiary : Palette.accent
    }

    private var draftText: String? {
        guard let draft = conversation.draft?.trimmingCharacters(in: .whitespacesAndNewlines),
              !draft.isEmpty else { return nil }
        return draft
    }

    private var accessibilityLabel: String {
        var description = displayName
        if conversation.isPinned { description += ", pinned" }
        if conversation.isMuted { description += ", muted" }
        if isTyping {
            description += ", typing"
        } else if let draft = draftText {
            description += ", Draft: \(draft)"
        } else {
            description += ", \(previewAccessibility ?? "no messages yet")"
        }
        if conversation.unreadCount > 0 {
            description += ", \(conversation.unreadCount) unread"
        }
        return description
    }

    private var previewAccessibility: String? {
        guard let preview = previewLineText else { return nil }
        return preview
    }

    private enum Preview {
        case text(String)
        /// `label` ("Photo", "Video", "Voice note", "Attachment") + SF Symbol.
        case attachment(label: String, systemImage: String)
        case call(String)
        case failed
    }

    private var previewLineText: String? {
        guard let preview else { return nil }
        switch preview {
        case let .text(s): return s
        case let .attachment(label, _): return label
        case let .call(s): return s
        case .failed: return "Not sent"
        }
    }

    private var preview: Preview? {
        guard let lastMessage else { return nil }
        if lastMessage.kind == .callLog, let log = lastMessage.callLog {
            switch log.state {
            case .completed: return .call("Call · \(log.durationText)")
            case .missed: return .call("Missed call")
            case .declined: return .call("Declined")
            case .unavailable: return .call("No answer")
            case .failed: return .call("Call failed")
            }
        }
        if lastMessage.isOutgoing, lastMessage.deliveryState == .failed { return .failed }
        if lastMessage.kind == .attachment {
            let mime = lastMessage.attachmentMeta?.mimeType.lowercased() ?? ""
            if mime.hasPrefix("audio/") { return .attachment(label: "Voice note", systemImage: "waveform") }
            if mime.hasPrefix("video/") { return .attachment(label: "Video", systemImage: "video.fill") }
            if mime.hasPrefix("image/") { return .attachment(label: "Photo", systemImage: "photo.fill") }
            return .attachment(label: "Attachment", systemImage: "paperclip")
        }
        if let text = lastMessage.text, !text.isEmpty { return .text(text) }
        return nil
    }

    @ViewBuilder
    private func previewLine(_ preview: Preview) -> some View {
        switch preview {
        case let .text(text):
            if lastMessage?.isOutgoing == true {
                Text("You: \(text)")
            } else if let groupSenderName {
                Text("\(groupSenderName): \(text)")
            } else {
                Text(text)
            }
        case let .attachment(label, systemImage):
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                Text(previewLabel(label))
            }
        case let .call(summary):
            HStack(spacing: 3) {
                Image(systemName: lastMessage?.callLog?.video == true ? "video.fill" : "phone.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(lastMessage?.callLog?.state == .completed ? Palette.textSecondary : Palette.unreachable)
                Text(summary)
                    .foregroundStyle(lastMessage?.callLog?.state == .completed ? Palette.textSecondary : Palette.unreachable)
            }
        case .failed:
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2.weight(.semibold))
                Text("Not sent")
            }
            .foregroundStyle(Palette.unreachable)
        }
    }

    private func previewLabel(_ label: String) -> String {
        if lastMessage?.isOutgoing == true { return "You: \(label)" }
        if let groupSenderName { return "\(groupSenderName): \(label)" }
        return label
    }

    private var timestamp: String? {
        let interval = conversation.lastMessageAt
        guard interval > 0 else { return nil }
        let date = Date(timeIntervalSince1970: interval)
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Yesterday"
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// One full-text search hit: which thread, who said it, and the matching
/// snippet with the query emphasised. Local history only.
private struct MessageSearchRow: View {
    let hit: Message
    let conversation: Conversation?
    let senderName: String
    let query: String

    private var title: String {
        guard let conversation else { return "Conversation" }
        if conversation.isGroup { return conversation.title }
        return conversation.title
    }

    private var snippet: String {
        if let text = hit.text, !text.isEmpty { return text }
        if let meta = hit.attachmentMeta { return meta.name }
        return "Message"
    }

    private var dateText: String {
        let date = Date(timeIntervalSince1970: hit.ts / 1000)
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.md) {
            AvatarView(alias: title, size: 40, seed: conversation?.isGroup == true ? (conversation?.groupID ?? conversation?.id) : conversation?.peerRoutingID)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    if !senderName.isEmpty {
                        Text(senderName)
                            .font(.caption)
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(dateText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Palette.textTertiary)
                }
                highlighted(snippet)
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs + 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(senderName): \(snippet)")
    }

    /// The snippet with every case-insensitive occurrence of the query in
    /// semibold accent, so the match is obvious at a glance.
    private func highlighted(_ text: String) -> Text {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return Text(text) }
        var result = Text("")
        var remaining = text[...]
        while let range = remaining.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            result = result + Text(String(remaining[..<range.lowerBound]))
            result = result + Text(String(remaining[range])).bold().foregroundStyle(Palette.accent)
            remaining = remaining[range.upperBound...]
        }
        return result + Text(String(remaining))
    }
}
