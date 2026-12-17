import MeshCore
import PhotosUI
import SwiftUI

/// The thread. Bubbles, composer, connection state — the core surface.
struct ChatView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var blob: BlobService
    @EnvironmentObject private var calls: CallService

    let conversationID: String
    @State private var draft = ""
    /// Picked media awaiting the compose sheet (preview + caption → send).
    @State private var pendingMedia: PendingMedia?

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
        let onAttachment = makeAttachmentHandler(for: conversation)
        return VStack(spacing: 0) {
            // Thread
            ScrollView {
                ScrollViewReader { proxy in
                    LazyVStack(spacing: Theme.Space.xs) {
                        // The trust story, once, quietly (Direction A / SimpleX
                        // pattern: an E2E notice at the start of every thread).
                        E2ENoticeRow(peerAlias: contact?.alias ?? conversation.title)
                        ForEach(Array(messageList.enumerated()), id: \.element.id) { index, message in
                            if isDayBoundary(at: index) {
                                DateSeparator(message: message)
                            }
                            MessageBubble(
                                message: message,
                                isOutgoing: message.isOutgoing,
                                peerAlias: contact?.alias ?? conversation.title,
                                peerBundle: contact?.identity,
                                onRetry: message.isOutgoing && message.deliveryState == .failed
                                    ? { messages.retryFailed(messageID: message.id) }
                                    : nil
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
                onAttachment: onAttachment
            )
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(Palette.surfaceElevated)
        }
        .background(Palette.background)
        .sheet(item: $pendingMedia) { media in
            AttachmentComposeView(
                media: media,
                onSend: { caption in
                    pendingMedia = nil
                    Task { [messages] in
                        await messages.sendAttachment(
                            convID: media.convID, data: media.data,
                            name: "photo.jpg", mimeType: media.mimeType,
                            caption: caption.isEmpty ? nil : caption
                        )
                    }
                },
                onCancel: { pendingMedia = nil }
            )
        }
        .navigationTitle(contact?.alias ?? conversation.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Calls (M6): audio + video, one call at a time. Connection
                // state deliberately stays out of the toolbar — it read as
                // "broken" by default (PLAN-v5 §7.5); the truthful banner
                // lives on the conversation list.
                HStack(spacing: Theme.Space.md) {
                    Button {
                        calls.startCall(convID: conversation.id, video: false)
                    } label: {
                        Image(systemName: "phone")
                    }
                    .disabled(calls.currentCall != nil)
                    Button {
                        calls.startCall(convID: conversation.id, video: true)
                    } label: {
                        Image(systemName: "video")
                    }
                    .disabled(calls.currentCall != nil)
                }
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

    /// True when this message starts a new calendar day (date separators).
    private func isDayBoundary(at index: Int) -> Bool {
        let message = messageList[index]
        if index == 0 { return true }
        let previous = messageList[index - 1]
        return !Calendar.current.isDate(Date(timeIntervalSince1970: message.ts / 1000), inSameDayAs: Date(timeIntervalSince1970: previous.ts / 1000))
    }

    /// Download incoming attachments lazily (relay blob store, PLAN §7).
    private func prefetchAttachments() {
        guard let peer = contact?.identity else { return }
        for message in messageList where !message.isOutgoing && message.kind == .attachment {
            guard let meta = message.attachmentMeta else { continue }
            Task { await blob.fetchAndStore(meta, peer: peer) }
        }
    }

    /// Camera originals can be 25–75 MB (ProRAW/48MP) — downscale before the
    /// relay upload (kept out-of-line so the Composer view-builder type-checks).
    private func makeAttachmentHandler(for conversation: Conversation) -> (Data) -> Void {
        let convID = conversation.id
        return { data in
            let prepared = ImageAttachment.prepare(data)
            let preview = prepared.flatMap { UIImage(data: $0.data) }
            pendingMedia = PendingMedia(
                convID: convID,
                data: prepared?.data ?? data,
                mimeType: prepared?.mimeType ?? "image/jpeg",
                preview: preview
            )
        }
    }
}

/// Media picked in the composer, waiting in the compose sheet (M6-UX).
struct PendingMedia: Identifiable {
    let id = UUID()
    let convID: String
    let data: Data
    let mimeType: String
    let preview: UIImage?
}

/// Full-screen compose sheet: image preview + caption, then send.
/// (iMessage-style — "add" shows the media; sending is explicit.)
struct AttachmentComposeView: View {
    let media: PendingMedia
    let onSend: (String) -> Void
    let onCancel: () -> Void

    @State private var caption = ""
    @FocusState private var captionFocused: Bool

    var body: some View {
        NavigationStack {
            ZStack {
                Palette.background.ignoresSafeArea()
                VStack(spacing: Theme.Space.md) {
                    if let preview = media.preview {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
                            .padding(.horizontal, Theme.Space.md)
                    } else {
                        EmptyStateView(icon: "photo", title: "Attachment ready", detail: "This media type will be sent as-is.")
                    }
                    Spacer()
                }
                .padding(.top, Theme.Space.md)
            }
            .navigationTitle("Send photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(Palette.bubbleOutgoingText)
                            .padding(Theme.Space.xxs)
                            .background(Palette.accent, in: Circle())
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: Theme.Space.sm) {
                    TextField("Add a caption…", text: $caption, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($captionFocused)
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.sm)
            }
        }
        .preferredColorScheme(.light)
    }

    private func send() {
        onSend(caption.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// The trust story at the top of every thread — one quiet row, plain words.
struct E2ENoticeRow: View {
    let peerAlias: String

    var body: some View {
        Label {
            Text("End-to-end encrypted. Only you and \(peerAlias) can read this.")
                .font(.footnote)
                .foregroundStyle(Palette.textTertiary)
        } icon: {
            Image(systemName: "lock.shield")
                .font(.footnote)
                .foregroundStyle(Palette.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Space.xs)
        .accessibilityElement(children: .combine)
    }
}

/// Centered day marker between message groups.
struct DateSeparator: View {
    let message: Message

    var body: some View {
        Text(Self.formatter.string(from: Date(timeIntervalSince1970: message.ts / 1000)))
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(Palette.textTertiary)
            .textCase(.uppercase)
            .padding(.vertical, Theme.Space.xs)
            .frame(maxWidth: .infinity)
    }

    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
}

/// One message. Outgoing: accent bubble, right. Incoming: surface bubble, left.
/// Attachments render as images once fetched; a quiet placeholder until then.
/// Failed outgoing messages are red with "Not sent · tap to retry" (PLAN-v5 §6.2).
struct MessageBubble: View {
    @EnvironmentObject private var blob: BlobService

    let message: Message
    let isOutgoing: Bool
    let peerAlias: String
    let peerBundle: IdentityPublicBundle?
    /// Set on failed outgoing messages — tap the bubble to retry.
    var onRetry: (() -> Void)? = nil

    var body: some View {
        // Ended calls render as centered rows, not bubbles (M6).
        if message.kind == .callLog {
            CallLogRow(log: message.callLog ?? CallLog(video: false, state: .failed, durationMs: 0), isOutgoing: isOutgoing)
        } else {
            messageBubble
        }
    }

    private var isFailed: Bool {
        isOutgoing && message.deliveryState == .failed
    }

    private var messageBubble: some View {
        HStack(alignment: .bottom, spacing: Theme.Space.xs) {
            if isOutgoing { Spacer(minLength: Theme.Space.xl * 2) }

            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 2) {
                if message.kind == .attachment, let meta = message.attachmentMeta {
                    attachmentContent(meta)
                    // Live upload percent + speed while the blob is in flight.
                    if isOutgoing, message.state == MessageDeliveryState.sending.rawValue,
                       let progress = blob.uploadProgress[message.id] {
                        Text(Self.uploadStatusLine(progress))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Palette.bubbleOutgoingText.opacity(0.85))
                    }
                    // Caption rides in the sealed payload alongside the image.
                    if let caption = message.text, !caption.isEmpty {
                        Text(caption)
                            .textSelection(.enabled)
                    }
                } else if let text = message.text, !text.isEmpty {
                    Text(text)
                        .textSelection(.enabled)
                }
                // Delivery state — legible, honest (PLAN-v5 §4.1): glyph +
                /// plain word at caption size, not a 9 pt ornament.
                if isOutgoing, let state = message.deliveryState {
                    HStack(spacing: 3) {
                        if let icon = state.icon {
                            Image(systemName: icon)
                                .font(.caption2)
                                .foregroundStyle(state == .failed
                                    ? Palette.bubbleOutgoingText
                                    : Palette.bubbleOutgoingText.opacity(0.85))
                        }
                        Text(state == .failed ? "Not sent" : (state.label ?? ""))
                            .font(.caption2)
                            .foregroundStyle(Palette.bubbleOutgoingText.opacity(0.85))
                        Text(timeString)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Palette.bubbleOutgoingText.opacity(0.75))
                    }
                } else {
                    Text(timeString)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.bubble)
                    .fill(isFailed ? Palette.unreachable : (isOutgoing ? Palette.bubbleOutgoing : Palette.surface))
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.bubble))
            .onTapGesture {
                if isFailed { onRetry?() }
            }
            .accessibilityHint(isFailed ? "Double-tap to retry sending" : "")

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

    /// "42% · 318 KB/s" — live upload counter on the outgoing bubble.
    static func uploadStatusLine(_ progress: BlobService.UploadProgress) -> String {
        let pct = progress.total > 0
            ? Int((Double(progress.sent) / Double(progress.total) * 100).rounded())
            : 0
        let elapsed = max(0.5, Date().timeIntervalSince(progress.startedAt))
        let bytesPerSecond = Int64(Double(progress.sent) / elapsed)
        let speed = ByteCountFormatter.string(fromByteCount: bytesPerSecond, countStyle: .file)
        return "\(pct)% · \(speed)/s"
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
