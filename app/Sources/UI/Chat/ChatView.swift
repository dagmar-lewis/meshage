import ChatCore
import PhotosUI
import SwiftUI

/// The thread. Bubbles, composer, connection state — the core surface.
struct ChatView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var blob: BlobService

    let conversationID: String
    @State private var draft = ""

    private var conversation: Conversation? {
        store.conversation(id: conversationID)
    }

    private var contact: Contact? {
        conversation.flatMap { store.contact(routingID: $0.peerRoutingID) }
    }

    private var messageList: [Message] {
        store.messagesByConv[conversationID] ?? []
    }

    var body: some View {
        if let conversation {
            content(conversation)
        } else {
            EmptyStateView(icon: "questionmark.bubble", title: "Conversation not found", detail: "This conversation no longer exists.")
        }
    }

    private func content(_ conversation: Conversation) -> some View {
        VStack(spacing: 0) {
            // Thread
            ScrollView {
                ScrollViewReader { proxy in
                    LazyVStack(spacing: Theme.Space.xs) {
                        ForEach(messageList, id: \.id) { message in
                            MessageBubble(
                                message: message,
                                isOutgoing: message.isOutgoing,
                                peerAlias: contact?.alias ?? conversation.title,
                                peerBundle: contact?.identity
                            )
                            .id(message.id)
                        }
                        if messages.typingFrom.contains(conversation.peerRoutingID) {
                            HStack {
                                TypingIndicator(alias: contact?.alias ?? conversation.title)
                                Spacer()
                            }
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                }
            }
            .defaultScrollAnchor(.bottom)

            Divider().overlay(Palette.separator)

            // Composer
            Composer(
                draft: $draft,
                onSend: { text in
                    let convID = conversation.id
                    draft = ""
                    Task { await messages.send(convID: convID, text: text) }
                },
                onTyping: { messages.setTyping(convID: conversation.id) },
                onAttachment: { data in
                    let convID = conversation.id
                    Task {
                        await messages.sendAttachment(
                            convID: convID, data: data,
                            name: "photo.jpg", mimeType: "image/jpeg"
                        )
                    }
                }
            )
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(Palette.surfaceElevated)
        }
        .background(Palette.background)
        .navigationTitle(contact?.alias ?? conversation.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ConnectionBadge(
                    state: messages.reachability[conversation.peerRoutingID]
                        ?? (messages.relayState == .connected ? .relayed : .offline)
                )
            }
        }
        .onAppear {
            messages.markConversationRead(convID: conversation.id)
            prefetchAttachments()
        }
        .onChange(of: messageList.count) { _, _ in
            messages.markConversationRead(convID: conversation.id)
        }
    }

    /// Download incoming attachments lazily (relay blob store, PLAN §7).
    private func prefetchAttachments() {
        guard let peer = contact?.identity else { return }
        for message in messageList where !message.isOutgoing && message.kind == .attachment {
            guard let meta = message.attachmentMeta else { continue }
            Task { await blob.fetchAndStore(meta, peer: peer) }
        }
    }
}

/// One message. Outgoing: accent bubble, right. Incoming: surface bubble, left.
/// Attachments render as images once fetched; a quiet placeholder until then.
struct MessageBubble: View {
    @EnvironmentObject private var blob: BlobService

    let message: Message
    let isOutgoing: Bool
    let peerAlias: String
    let peerBundle: IdentityPublicBundle?

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Space.xs) {
            if isOutgoing { Spacer(minLength: Theme.Space.xl * 2) }

            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 2) {
                if message.kind == .attachment, let meta = message.attachmentMeta {
                    attachmentContent(meta)
                } else if let text = message.text, !text.isEmpty {
                    Text(text)
                        .textSelection(.enabled)
                }
                // Delivery state — quiet, always legible on outgoing bubbles.
                if isOutgoing, let state = message.deliveryState {
                    HStack(spacing: 3) {
                        if let icon = state.icon {
                            Image(systemName: icon)
                                .font(.system(size: 9))
                                .foregroundStyle(Palette.bubbleOutgoingText.opacity(0.75))
                        }
                        Text(timeString)
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.bubbleOutgoingText.opacity(0.75))
                    }
                } else {
                    Text(timeString)
                        .font(.system(size: 10))
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.bubble)
                    .fill(isOutgoing ? Palette.bubbleOutgoing : Palette.surface)
            )

            if !isOutgoing { Spacer(minLength: Theme.Space.xl * 2) }
        }
    }

    @ViewBuilder
    private func attachmentContent(_ meta: AttachmentMeta) -> some View {
        if let url = BlobService.localURL(for: meta.blobID) as URL?,
           FileManager.default.fileExists(atPath: url.path),
           let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 240)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md))
        } else if blob.failures.contains(meta.blobID) {
            Label("Couldn't fetch", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.unreachable)
        } else {
            HStack(spacing: Theme.Space.xs) {
                ProgressView()
                    .tint(isOutgoing ? Palette.bubbleOutgoingText : Palette.accent)
                Text(meta.name)
                    .font(.caption)
                    .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.8) : Palette.textSecondary)
            }
        }
    }

    private var timeString: String {
        let date = Date(timeIntervalSince1970: message.ts / 1000)
        return date.formatted(date: .omitted, time: .shortened)
    }
}

/// Three-dot typing indicator with a gentle pulse (spring, critically damped).
struct TypingIndicator: View {
    let alias: String
    @State private var phase = false

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            HStack(spacing: 4) {
                ForEach(0..<3) { index in
                    Circle()
                        .fill(Palette.textSecondary)
                        .frame(width: 6, height: 6)
                        .offset(y: phase ? -3 : 0)
                        .animation(
                            .spring(response: 0.3, dampingFraction: 1.0)
                                .repeatForever()
                                .delay(Double(index) * 0.12),
                            value: phase
                        )
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.md)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.bubble).fill(Palette.surface))

            Text("\(alias) is typing")
                .font(.caption)
                .foregroundStyle(Palette.textTertiary)
        }
        .onAppear { phase = true }
    }
}

struct Composer: View {
    @Binding var draft: String
    let onSend: (String) -> Void
    let onTyping: () -> Void
    let onAttachment: (Data) -> Void
    @State private var photoItem: PhotosPickerItem?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            PhotosPicker(selection: $photoItem, matching: .images) {
                Image(systemName: "plus.circle")
                    .font(.title2)
                    .foregroundStyle(Palette.accent)
                    .frame(width: 38, height: 38)
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    defer { photoItem = nil }
                    if let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty {
                        onAttachment(data)
                    }
                }
            }

            TextField("Message", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($focused)
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
                .background(Palette.background, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                .submitLabel(.send)
                .onSubmit(send)
                .onChange(of: draft) { _, newValue in
                    if !newValue.isEmpty { onTyping() }
                }

            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(Palette.bubbleOutgoingText)
                    .frame(width: 38, height: 38)
                    .background(
                        Circle().fill(
                            draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Palette.textTertiary.opacity(0.4)
                                : Palette.accent
                        )
                    )
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onSend(text)
    }
}
