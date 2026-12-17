import SwiftUI

/// Conversation list — where am I, who can I talk to, what's new (PLAN-v5 §7.5).
/// Rows show the same things every messenger shows (preview, time, unread) so
/// Meshage reads as a real messenger; connection state stays out of the rows
/// (it was the default badge and read as "broken") and lives in one banner.
struct ConversationsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var identity: IdentityManager

    var body: some View {
        NavigationStack {
            Group {
                if store.conversations.isEmpty {
                    VStack {
                        EmptyStateView(
                            icon: "bubble.left.and.bubble.right",
                            title: "No conversations yet",
                            detail: "Add a contact by scanning their card — then chat directly over your shared network, or through a relay when you're apart."
                        )
                        NavigationLink(value: "add-contact") {
                            Label("Add a contact", systemImage: "qrcode.viewfinder")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Palette.accent)
                        }
                        .padding(.bottom, Theme.Space.xl)
                    }
                } else {
                    List {
                        ConnectionBanner(state: messages.relayState)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        ForEach(store.conversations) { conv in
                            NavigationLink(value: conv.id) {
                                ConversationRow(
                                    conversation: conv,
                                    contact: store.contact(routingID: conv.peerRoutingID),
                                    lastMessage: store.messagesByConv[conv.id]?.last,
                                    isTyping: messages.typingFrom.contains(conv.peerRoutingID)
                                )
                            }
                            .listRowSeparatorTint(Palette.separator)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(Palette.background)
                }
            }
            .background(Palette.background)
            .navigationTitle("Chats")
            .navigationDestination(for: String.self) { value in
                if value == "add-contact" {
                    AddContactView()
                } else if store.conversation(id: value) != nil {
                    ChatView(conversationID: value)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: "add-contact") {
                        Image(systemName: "qrcode.viewfinder")
                    }
                }
            }
        }
    }
}

/// One slim, truthful banner: only appears when the relay is down or dialing.
/// Tap target for the connection sheet (route line lands with the network
/// docs work); HIG: don't badge or nag when everything is fine.
struct ConnectionBanner: View {
    let state: RelayConnectionState

    private var content: (text: String, color: Color, icon: String)? {
        switch state {
        case .connected, .idle:
            return nil // nothing to say — say nothing
        case .connecting:
            return ("Connecting…", Palette.relayed, "antenna.radiowaves.left.and.right")
        case let .failed(reason):
            let label = reason.contains("reconnect") ? reason : "Reconnecting…"
            return (label, Palette.unreachable, "exclamationmark.triangle")
        }
    }

    var body: some View {
        if let content {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: content.icon)
                    .font(.footnote.weight(.medium))
                Text(content.text)
                    .font(.footnote.weight(.medium))
                Spacer()
            }
            .foregroundStyle(content.color)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xs)
            .background(content.color.opacity(0.10))
        }
    }
}

struct ConversationRow: View {
    let conversation: Conversation
    let contact: Contact?
    let lastMessage: Message?
    let isTyping: Bool

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            AvatarView(alias: contact?.alias ?? conversation.title, size: 48)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(contact?.alias ?? conversation.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: Theme.Space.sm)
                    if let time = timestamp {
                        Text(time)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(conversation.unreadCount > 0 ? Palette.accent : Palette.textTertiary)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                    Group {
                        if isTyping {
                            Text("typing…").italic().foregroundStyle(Palette.accent)
                        } else if let preview {
                            previewLine(preview)
                        } else {
                            Text("Say hello").foregroundStyle(Palette.textTertiary)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if conversation.unreadCount > 0 {
                        Text("\(conversation.unreadCount)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Palette.bubbleOutgoingText)
                            .padding(.horizontal, Theme.Space.xs + 2)
                            .padding(.vertical, 2)
                            .background(Palette.accent, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(contact?.alias ?? conversation.title), \(isTyping ? "typing" : previewAccessibility ?? "no messages yet")\(unreadLabel)")
    }

    private var unreadLabel: String {
        conversation.unreadCount > 0 ? ", \(conversation.unreadCount) unread" : ""
    }

    private var previewAccessibility: String? {
        guard let preview = previewLineText else { return nil }
        return preview
    }

    private enum Preview {
        case text(String)
        case photo
        case call(String)
        case failed
    }

    private var previewLineText: String? {
        guard let preview else { return nil }
        switch preview {
        case let .text(s): return s
        case .photo: return "Photo"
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
        if lastMessage.kind == .attachment { return .photo }
        if let text = lastMessage.text, !text.isEmpty { return .text(text) }
        return nil
    }

    @ViewBuilder
    private func previewLine(_ preview: Preview) -> some View {
        switch preview {
        case let .text(text):
            Text((lastMessage?.isOutgoing ?? false) ? "You: \(text)" : text)
        case .photo:
            Label((lastMessage?.isOutgoing ?? false) ? "You: Photo" : "Photo", systemImage: "photo")
        case let .call(summary):
            Label(summary, systemImage: lastMessage?.callLog?.video == true ? "video" : "phone")
        case .failed:
            Label("Not sent", systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(Palette.unreachable)
        }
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

/// Identity avatar: initial on a soft accent disc. No photos stored (privacy).
struct AvatarView: View {
    let alias: String
    var size: CGFloat = 44

    var body: some View {
        Circle()
            .fill(Palette.accentSoft)
            .frame(width: size, height: size)
            .overlay(
                Text(String(alias.first.map { String($0) } ?? "?").uppercased())
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(Palette.accent)
            )
            .accessibilityHidden(true)
    }
}
