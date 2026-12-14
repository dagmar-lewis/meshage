import SwiftUI

/// Conversation list — where am I, who can I talk to, what's new.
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
                        ForEach(store.conversations) { conv in
                            NavigationLink(value: conv.id) {
                                ConversationRow(
                                    conversation: conv,
                                    contact: store.contact(routingID: conv.peerRoutingID),
                                    reachability: messages.reachability[conv.peerRoutingID],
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

struct ConversationRow: View {
    let conversation: Conversation
    let contact: Contact?
    let reachability: ReachabilityState?
    let isTyping: Bool

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            AvatarView(alias: contact?.alias ?? conversation.title)

            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                HStack {
                    Text(contact?.alias ?? conversation.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(Palette.textPrimary)
                    if isTyping {
                        Text("typing…")
                            .font(.caption)
                            .foregroundStyle(Palette.accent)
                    }
                    Spacer()
                    if conversation.unreadCount > 0 {
                        Text("\(conversation.unreadCount)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.bubbleOutgoingText)
                            .padding(.horizontal, Theme.Space.xs + 2)
                            .padding(.vertical, 2)
                            .background(Palette.accent, in: Capsule())
                    }
                }
                if let contact {
                    ConnectionBadge(state: reachability ?? .offline)
                }
            }
        }
        .padding(.vertical, Theme.Space.xxs)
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
    }
}
