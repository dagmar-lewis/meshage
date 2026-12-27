import MeshCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The thread. Bubbles, glass composer, connection state — the core surface.
struct ChatView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var blob: BlobService
    @EnvironmentObject private var calls: CallService
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var appearance: ThemeManager

    let conversationID: String
    @State private var draft = ""
    /// Picked media awaiting the compose sheet (preview + caption → send).
    @State private var pendingMedia: PendingMedia?
    @State private var replyTarget: Message?
    @State private var reactionTarget: Message?
    @State private var editingMessage: Message?
    @State private var editText = ""
    @State private var activeAlert: ActiveAlert?
    @State private var activeDialog: ActiveDialog?
    @State private var viewingImage: AttachmentPreview?
    @State private var viewingVideo: AttachmentPreview?
    @State private var showProfile = false
    @State private var showGroupInfo = false
    /// Debug/verification hook: `-debug.openProfile` opens the profile once
    /// after launching into a thread.
    @State private var didHandleDebugProfile = false
    @State private var isRecordingVoice = false
    @State private var isShowingFileImporter = false
    /// The conversation whose saved draft we've loaded into `draft`.
    @State private var loadedDraftFor: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let reactionEmojis = ["👍", "❤️", "😂", "😮", "😢", "🙏"]
    private static let disappearingOptions: [DisappearingOption] = [
        DisappearingOption(title: "Off", seconds: 0),
        DisappearingOption(title: "1 hour", seconds: 3600),
        DisappearingOption(title: "1 day", seconds: 86_400),
        DisappearingOption(title: "7 days", seconds: 604_800),
    ]

    private var conversation: Conversation? {
        store.conversation(id: conversationID)
    }

    private var contact: Contact? {
        conversation.flatMap { store.contact(routingID: $0.peerRoutingID) }
    }

    private var messageList: [Message] {
        store.messagesByConv[conversationID] ?? []
    }

    private var isGroup: Bool {
        conversation?.isGroup == true
    }

    private var peerAlias: String {
        if let conversation, conversation.isGroup { return conversation.title }
        return contact?.displayName ?? conversation?.title ?? "Contact"
    }

    var body: some View {
        Group {
            if let conversation {
                content(conversation)
            } else {
                EmptyStateView(
                    icon: "questionmark.bubble",
                    title: "Conversation not found",
                    detail: "This conversation no longer exists."
                )
                .background(Palette.background)
            }
        }
        .modifier(HideTabBarInCompactWidth())
    }

    private func content(_ conversation: Conversation) -> some View {
        let convID = conversation.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 5) {
                    // The trust story, once, quietly.
                    E2ENoticeRow(peerAlias: peerAlias, isGroup: conversation.isGroup)
                        .padding(.bottom, Theme.Space.xs)

                    ForEach(Array(messageList.enumerated()), id: \.element.id) { index, message in
                        if isDayBoundary(at: index) {
                            DateSeparator(message: message)
                                .padding(.top, index == 0 ? Theme.Space.xxs : Theme.Space.md)
                                .padding(.bottom, Theme.Space.xs)
                        }
                        row(for: message, conversation: conversation, index: index)
                            .id(message.id)
                    }
                    if messages.typingFrom.contains(conversation.peerRoutingID) {
                        HStack {
                            TypingIndicator(alias: peerAlias)
                            Spacer(minLength: 0)
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                        .padding(.top, Theme.Space.xxs)
                    }
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.top, Theme.Space.xs)
                // Keep the newest message clear of the bottom fade band at
                // rest; older messages enter the fade as they scroll past.
                .padding(.bottom, Theme.Space.xxl + Theme.Space.md)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .modifier(ChatScrollEdgeEffect())
            .mask(ChatBottomFadeMask())
            .onChange(of: messageList.count) { _, _ in
                guard let last = messageList.last else { return }
                if reduceMotion {
                    proxy.scrollTo(last.id, anchor: .bottom)
                } else {
                    withAnimation(Theme.Motion.quickSpring) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .background(Color.clear)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let contact, contact.isBlocked {
                blockedBanner(contact)
            } else {
                Composer(
                    draft: $draft,
                    reply: replyPreview,
                    onCancelReply: { replyTarget = nil },
                    onSend: { text in
                        let replyTo = replyTarget?.id
                        draft = ""
                        replyTarget = nil
                        store.setDraft(convID: convID, draft: nil)
                        Task { await messages.send(convID: convID, text: text, replyTo: replyTo) }
                    },
                    onTyping: { messages.setTyping(convID: convID) },
                    onMediaPicked: { item in handlePickedItem(item) },
                    onPickFile: { isShowingFileImporter = true },
                    onVoiceNote: { isRecordingVoice = true }
                )
                .padding(.horizontal, Theme.Space.sm)
                .padding(.top, Theme.Space.xs)
                .padding(.bottom, Theme.Space.xs)
            }
        }
        // A thread is a conversation, not a newspaper column: on iPad the
        // content keeps a comfortable measure and centres.
        .frame(maxWidth: Theme.Layout.threadMaxWidth)
        .frame(maxWidth: .infinity)
        .background {
            ChatBackgroundView(
                theme: appearance.themeID,
                kind: appearance.backgroundKind,
                photoImage: appearance.photoImage,
                blur: appearance.photoBlur,
                dim: appearance.photoDim
            )
            .ignoresSafeArea()
        }
        .sheet(item: $pendingMedia) { media in
            AttachmentComposeView(
                media: media,
                onSend: { caption in
                    pendingMedia = nil
                    Task { [messages] in
                        await messages.sendAttachment(
                            convID: media.convID, data: media.data,
                            name: media.name, mimeType: media.mimeType,
                            caption: caption.isEmpty ? nil : caption,
                            durationMs: media.durationMs
                        )
                    }
                },
                onCancel: { pendingMedia = nil }
            )
        }
        .sheet(isPresented: $isRecordingVoice) {
            VoiceNoteRecorderView(
                onSend: { data, durationMs in
                    isRecordingVoice = false
                    Task { [messages] in
                        await messages.sendAttachment(
                            convID: convID, data: data,
                            name: "Voice note.m4a", mimeType: "audio/mp4",
                            durationMs: durationMs
                        )
                    }
                },
                onCancel: { isRecordingVoice = false }
            )
        }
        .fullScreenCover(item: $viewingImage) { preview in
            ImageViewer(url: preview.url, name: preview.name)
        }
        .fullScreenCover(item: $viewingVideo) { preview in
            VideoPlayerView(url: preview.url, name: preview.name)
        }
        .overlay {
            if let target = reactionTarget, let conversation = self.conversation {
                ReactionPicker(
                    emojis: Self.reactionEmojis,
                    selected: myReaction(for: target)?.emoji,
                    onPick: { emoji in
                        reactionTarget = nil
                        toggleReaction(emoji, on: target, convID: conversation.id)
                    },
                    onDismiss: { reactionTarget = nil }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(reduceMotion ? nil : Theme.Motion.quickSpring, value: reactionTarget?.id)
        .alert(
            alertTitle,
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { presented in
                    if !presented {
                        activeAlert = nil
                        editingMessage = nil
                    }
                }
            )
        ) {
            if let alert = activeAlert, case .edit = alert {
                TextField("Message", text: $editText)
                Button("Save") { saveEdit() }
                Button("Cancel", role: .cancel) {
                    activeAlert = nil
                    editingMessage = nil
                }
            } else {
                Button("OK", role: .cancel) { activeAlert = nil }
            }
        } message: {
            Text(alertMessage)
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(
                get: { activeDialog != nil },
                set: { if !$0 { activeDialog = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let dialog = activeDialog {
                switch dialog {
                case let .deleteEveryone(message):
                    Button("Delete for everyone", role: .destructive) {
                        activeDialog = nil
                        Task { await messages.deleteForEveryone(message) }
                    }
                    Button("Cancel", role: .cancel) { activeDialog = nil }
                case let .deleteForMe(message):
                    Button("Delete for me", role: .destructive) {
                        activeDialog = nil
                        store.deleteMessageLocally(id: message.id)
                    }
                    Button("Cancel", role: .cancel) { activeDialog = nil }
                }
            }
        } message: {
            Text(dialogMessage)
        }
        .fileImporter(
            isPresented: $isShowingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
        .navigationTitle(peerAlias)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Palette.background, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    if conversation.isGroup {
                        showGroupInfo = true
                    } else {
                        showProfile = true
                    }
                } label: {
                    HStack(spacing: 7) {
                        AvatarView(
                            alias: conversation.isGroup ? conversation.title : (contact?.alias ?? peerAlias),
                            size: 28,
                            seed: conversation.isGroup ? (conversation.groupID ?? conversation.id) : (contact?.routingID ?? conversation.peerRoutingID)
                        )
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 4) {
                                Text(peerAlias)
                                    .font(.headline)
                                    .foregroundStyle(Palette.textPrimary)
                                    .lineLimit(1)
                                if let contact, !conversation.isGroup, contact.verifiedAt > 0 {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Palette.accent)
                                        .accessibilityLabel("Safety number verified in person")
                                }
                            }
                            if conversation.isGroup {
                                Text("\(conversation.groupMembers.count) members")
                                    .font(.caption2)
                                    .foregroundStyle(Palette.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(conversation.isGroup ? "\(peerAlias), group info" : "\(peerAlias), view profile")
                .accessibilityHint(conversation.isGroup ? "Shows members and group settings" : "Shows profile and shared media")
            }
            ToolbarItem(placement: .topBarTrailing) {
                // Calls (M6): audio + video, one call at a time — 1:1 only.
                // Connection state deliberately stays out of the toolbar — it
                // belongs in the Chats banner and its route sheet.
                HStack(spacing: Theme.Space.md) {
                    Menu {
                        ForEach(Self.disappearingOptions) { option in
                            Button {
                                Task { await messages.setDisappearing(convID: conversation.id, seconds: option.seconds) }
                            } label: {
                                if conversation.disappearSeconds == option.seconds {
                                    Label(option.title, systemImage: "checkmark")
                                } else {
                                    Text(option.title)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "timer")
                    }
                    .accessibilityLabel("Disappearing messages")
                    if !conversation.isGroup {
                        Button {
                            calls.startCall(convID: conversation.id, video: false)
                        } label: {
                            Image(systemName: "phone")
                        }
                        .disabled(calls.currentCall != nil)
                        .accessibilityLabel("Call")
                        Button {
                            calls.startCall(convID: conversation.id, video: true)
                        } label: {
                            Image(systemName: "video")
                        }
                        .disabled(calls.currentCall != nil)
                        .accessibilityLabel("Video call")
                    }
                }
            }
        }
        .sheet(isPresented: $showGroupInfo) {
            GroupInfoView(conversationID: conversation.id)
        }
        .navigationDestination(isPresented: $showProfile) {
            if let contact, !conversation.isGroup {
                ProfileView(
                    routingID: contact.routingID,
                    conversationID: conversation.id,
                    onMessage: { showProfile = false }
                )
            }
        }
        .onAppear {
            let debugOpenProfile = ProcessInfo.processInfo.arguments.contains("-debug.openProfile")
                || ProcessInfo.processInfo.arguments.contains("-debug.openChatSettings")
            if !didHandleDebugProfile, debugOpenProfile {
                didHandleDebugProfile = true
                showProfile = true
            }
            if loadedDraftFor != conversation.id {
                draft = conversation.draft ?? ""
                loadedDraftFor = conversation.id
            }
            messages.warmDirectSession(convID: conversation.id)
            messages.markConversationRead(convID: conversation.id)
            prefetchAttachments()
        }
        .onChange(of: messageList.count) { _, _ in
            messages.markConversationRead(convID: conversation.id)
        }
        .task(id: draft) {
            let convID = conversation.id
            let text = draft
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                store.setDraft(convID: convID, draft: text.isEmpty ? nil : text)
            }
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(for message: Message, conversation: Conversation, index: Int) -> some View {
        switch message.kind {
        case .system:
            SystemNoticeRow(text: message.text ?? "")
        case .gap:
            GapDividerRow()
        default:
            // In a group, the bubble names who sent it and carries the
            // sender's identity bundle (attachments may need it).
            let incomingGroupSender: Contact? = conversation.isGroup && !message.isOutgoing
                ? store.memberContact(routingID: message.senderRoutingID, in: conversation)
                : nil
            let bubbleContact = incomingGroupSender ?? contact
            MessageBubble(
                message: message,
                isOutgoing: message.isOutgoing,
                position: bubblePosition(at: index),
                peerAlias: bubbleContact?.displayName ?? conversation.title,
                peerBundle: bubbleContact?.identity,
                senderName: incomingGroupSender?.displayName,
                reply: quotedReply(for: message, conversation: conversation),
                reactions: message.deletedAt == nil ? reactionSummaries(for: message) : [],
                actions: actions(for: message),
                onOpenImage: { url, name in
                    viewingImage = AttachmentPreview(url: url, name: name)
                },
                onOpenVideo: { url, name in
                    viewingVideo = AttachmentPreview(url: url, name: name)
                },
                onRetry: message.isOutgoing && message.deliveryState == .failed
                    ? { messages.retryFailed(messageID: message.id) }
                    : nil,
                // Tap an ended call to place it again (same kind: voice/video).
                onCallBack: message.kind == .callLog
                    ? { calls.startCall(convID: conversation.id, video: message.callLog?.video ?? false) }
                    : nil
            )
        }
    }

    /// Neighbouring messages from the same side within five minutes share a
    /// bubble group (tight inner corners, small gaps); everything else stands
    /// alone. Day boundaries always break the group.
    private func bubblePosition(at index: Int) -> BubblePosition {
        let message = messageList[index]
        guard !isGroupBreaker(message) else { return .single }

        func joins(_ other: Message) -> Bool {
            guard !isGroupBreaker(other) else { return false }
            return other.isOutgoing == message.isOutgoing
                && other.kind == message.kind
                && abs(other.ts - message.ts) <= 300_000
        }
        let joinsPrevious = index > 0 && joins(messageList[index - 1]) && !isDayBoundary(at: index)
        let joinsNext = index + 1 < messageList.count
            && joins(messageList[index + 1])
            && !isDayBoundary(at: index + 1)
        switch (joinsPrevious, joinsNext) {
        case (false, false): return .single
        case (false, true): return .first
        case (true, true): return .middle
        case (true, false): return .last
        }
    }

    private func isGroupBreaker(_ message: Message) -> Bool {
        switch message.kind {
        case .callLog, .system, .gap: return true
        default: return false
        }
    }

    private func blockedBanner(_ contact: Contact) -> some View {
        HStack(spacing: Theme.Space.sm) {
            IconTile(systemImage: "hand.raised.fill", tint: Palette.textSecondary, size: 34)
            Text("You blocked \(contact.displayName).")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: 0)
            Button("Unblock") {
                messages.setBlocked(false, routingID: contact.routingID)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Palette.accent)
            .padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, 6)
            .background(Palette.accentSoft, in: Capsule())
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs)
        .background(Palette.surface)
        .overlay(alignment: .top) { Hairline() }
    }

    // MARK: - Message actions

    private func actions(for message: Message) -> MessageActions {
        let convID = conversationID
        return MessageActions(
            reply: { replyTarget = message },
            react: { reactionTarget = message },
            copy: { UIPasteboard.general.string = message.text ?? "" },
            edit: {
                editText = message.text ?? ""
                editingMessage = message
                activeAlert = .edit
            },
            deleteForEveryone: { activeDialog = .deleteEveryone(message) },
            deleteForMe: {
                if message.isOutgoing {
                    store.deleteMessageLocally(id: message.id)
                } else {
                    activeDialog = .deleteForMe(message)
                }
            },
            toggleReaction: { emoji in
                toggleReaction(emoji, on: message, convID: convID)
            }
        )
    }

    private func myReaction(for message: Message) -> Reaction? {
        store.reactionsByMessage[message.id]?.first {
            $0.senderRoutingID == identity.accountRoutingID && !$0.emoji.isEmpty
        }
    }

    private func toggleReaction(_ emoji: String, on message: Message, convID: String) {
        let togglingOff = myReaction(for: message)?.emoji == emoji
        Task {
            await messages.sendReaction(to: message.id, emoji: togglingOff ? "" : emoji, convID: convID)
        }
    }

    private func reactionSummaries(for message: Message) -> [ReactionSummary] {
        guard let reactions = store.reactionsByMessage[message.id], !reactions.isEmpty else { return [] }
        var order: [String] = []
        var counts: [String: Int] = [:]
        var mine: Set<String> = []
        for reaction in reactions where !reaction.emoji.isEmpty {
            if counts[reaction.emoji] == nil { order.append(reaction.emoji) }
            counts[reaction.emoji, default: 0] += 1
            if reaction.senderRoutingID == identity.accountRoutingID { mine.insert(reaction.emoji) }
        }
        return order.map {
            ReactionSummary(emoji: $0, count: counts[$0] ?? 0, isMine: mine.contains($0))
        }
    }

    // MARK: - Replies / snippets

    private var replyPreview: ReplyPreview? {
        guard let replyTarget, let conversation else { return nil }
        return ReplyPreview(
            title: senderLabel(for: replyTarget, conversation: conversation),
            snippet: contentSnippet(for: replyTarget)
        )
    }

    private func senderLabel(for message: Message, conversation: Conversation) -> String {
        if message.isOutgoing { return "You" }
        if conversation.isGroup {
            return store.memberAlias(routingID: message.senderRoutingID, in: conversation)
        }
        return contact?.displayName ?? conversation.title
    }

    private func quotedReply(for message: Message, conversation: Conversation) -> QuotedReply? {
        guard let replyID = message.replyTo else { return nil }
        let original = messageList.first { $0.id == replyID } ?? store.message(id: replyID)
        guard let original else {
            return QuotedReply(senderLabel: "Message", snippet: "Original message unavailable")
        }
        let label = senderLabel(for: original, conversation: conversation)
        if original.deletedAt != nil {
            return QuotedReply(senderLabel: label, snippet: "Message deleted")
        }
        return QuotedReply(senderLabel: label, snippet: contentSnippet(for: original))
    }

    private func contentSnippet(for message: Message) -> String {
        if message.deletedAt != nil { return "Message deleted" }
        switch message.kind {
        case .attachment:
            if let caption = message.text?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                return caption
            }
            if let meta = message.attachmentMeta {
                let mime = meta.mimeType.lowercased()
                if mime.hasPrefix("audio/") { return "Voice note" }
                if mime.hasPrefix("video/") { return "Video" }
                return mime.hasPrefix("image/") ? "Photo" : meta.name
            }
            return "Attachment"
        case .callLog:
            return "Call"
        case .gap:
            return "Some messages may be missing"
        case .system, .text, .receipt, .endpointUpdate:
            let text = message.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? "Message unavailable" : text
        }
    }

    // MARK: - Edit / dialogs / files

    private var alertTitle: String {
        guard let alert = activeAlert else { return "Can't attach file" }
        switch alert {
        case .edit: return "Edit message"
        case .file: return "Can't attach file"
        }
    }

    private var alertMessage: String {
        guard let alert = activeAlert else { return "" }
        switch alert {
        case .edit: return "Your contact will see the updated text."
        case let .file(reason): return reason
        }
    }

    private var dialogTitle: String {
        guard let dialog = activeDialog else { return "" }
        switch dialog {
        case .deleteEveryone: return "Delete for everyone?"
        case .deleteForMe: return "Delete message?"
        }
    }

    private var dialogMessage: String {
        guard let dialog = activeDialog else { return "" }
        switch dialog {
        case .deleteEveryone: return "This removes the message for both you and your contact."
        case .deleteForMe: return "It stays on your contact's device."
        }
    }

    private func saveEdit() {
        guard let message = editingMessage else {
            activeAlert = nil
            return
        }
        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        activeAlert = nil
        editingMessage = nil
        guard !text.isEmpty, text != message.text else { return }
        Task { await messages.editMessage(message, newText: text) }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else { return }
        let convID = conversationID
        let quality = MediaQuality.current(from: store)
        Task { @MainActor in
            let maxFileBytes = 25 * 1024 * 1024
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            let type = UTType(filenameExtension: url.pathExtension)
            // Videos are transcoded first — that is what brings a 4K clip down
            // to a sendable size. Images re-encode per the quality setting.
            // Everything else goes as-is when it fits under the relay's cap.
            if let type, type.conforms(to: .movie) || type.conforms(to: .video) {
                guard let prepared = await ImageAttachment.prepareVideo(url: url, quality: quality) else {
                    activeAlert = .file("That video is too large to send (25 MB limit).")
                    return
                }
                let name = prepared.mimeType == "video/mp4"
                    ? url.deletingPathExtension().lastPathComponent + ".mp4"
                    : url.lastPathComponent
                await messages.sendAttachment(
                    convID: convID, data: prepared.data, name: name,
                    mimeType: prepared.mimeType, durationMs: prepared.durationMs
                )
                return
            }

            if let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, fileSize > maxFileBytes {
                activeAlert = .file("This file is larger than 25 MB.")
                return
            }
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                activeAlert = .file("Couldn't read that file.")
                return
            }
            guard data.count <= maxFileBytes else {
                activeAlert = .file("This file is larger than 25 MB.")
                return
            }

            var payload = data
            var mimeType = type?.preferredMIMEType ?? "application/octet-stream"
            if let type, type.conforms(to: .image) {
                let prepared = await Task.detached(priority: .userInitiated) {
                    ImageAttachment.prepare(data, quality: quality)
                }.value
                if let prepared {
                    payload = prepared.data
                    mimeType = prepared.mimeType
                }
            }
            await messages.sendAttachment(
                convID: convID, data: payload, name: url.lastPathComponent, mimeType: mimeType
            )
        }
    }

    // MARK: - Helpers

    /// True when this message starts a new calendar day (date separators).
    private func isDayBoundary(at index: Int) -> Bool {
        let message = messageList[index]
        if index == 0 { return true }
        let previous = messageList[index - 1]
        return !Calendar.current.isDate(Date(timeIntervalSince1970: message.ts / 1000), inSameDayAs: Date(timeIntervalSince1970: previous.ts / 1000))
    }

    /// Download incoming attachments lazily (relay blob store, PLAN §7).
    private func prefetchAttachments() {
        guard let conversation else { return }
        for message in messageList where !message.isOutgoing && message.kind == .attachment && message.deletedAt == nil {
            guard let meta = message.attachmentMeta else { continue }
            let sender = conversation.isGroup
                ? store.memberContact(routingID: message.senderRoutingID, in: conversation)?.identity
                : contact?.identity
            Task { await blob.fetchAndStore(meta, peer: sender) }
        }
    }

    /// A picked photo or video: prepared off the main actor with the user's
    /// media-quality setting (2 MP JPEG / 720p H.264 at "Balanced"), then
    /// shown in the compose sheet with its caption field.
    private func handlePickedItem(_ item: PhotosPickerItem) {
        let convID = conversationID
        let quality = MediaQuality.current(from: store)
        let types = item.supportedContentTypes
        // A Live Photo carries both an image and a movie type — treat it as a photo.
        let isVideo = types.contains { $0.conforms(to: .movie) } && !types.contains { $0.conforms(to: .image) }
        Task { @MainActor in
            if isVideo {
                guard let picked = try? await item.loadTransferable(type: PickedVideo.self) else {
                    activeAlert = .file("Couldn't load that video.")
                    return
                }
                defer { try? FileManager.default.removeItem(at: picked.url) }
                guard let prepared = await ImageAttachment.prepareVideo(url: picked.url, quality: quality) else {
                    activeAlert = .file("That video is too large to send (25 MB limit).")
                    return
                }
                pendingMedia = PendingMedia(
                    convID: convID,
                    data: prepared.data,
                    mimeType: prepared.mimeType,
                    name: prepared.mimeType == "video/mp4" ? "Video.mp4" : "Video.mov",
                    preview: prepared.thumbnail,
                    durationMs: prepared.durationMs,
                    isVideo: true
                )
            } else {
                guard let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty else { return }
                // ImageIO downscaling of a 48 MP original takes a noticeable
                // moment — keep it off the main actor.
                let prepared = await Task.detached(priority: .userInitiated) {
                    ImageAttachment.prepare(data, quality: quality)
                }.value
                guard let prepared else {
                    activeAlert = .file("Couldn't read that photo.")
                    return
                }
                let name: String
                switch prepared.mimeType {
                case "image/heic", "image/heif": name = "photo.heic"
                case "image/png": name = "photo.png"
                default: name = "photo.jpg"
                }
                pendingMedia = PendingMedia(
                    convID: convID,
                    data: prepared.data,
                    mimeType: prepared.mimeType,
                    name: name,
                    preview: UIImage(data: prepared.data)
                )
            }
        }
    }
}

private struct DisappearingOption: Identifiable {
    let title: String
    let seconds: Int
    var id: Int { seconds }
}

private enum ActiveAlert: Identifiable {
    case edit
    case file(String)

    var id: String {
        switch self {
        case .edit: return "edit"
        case let .file(reason): return "file-\(reason)"
        }
    }
}

private enum ActiveDialog: Identifiable {
    case deleteEveryone(Message)
    case deleteForMe(Message)

    var id: String {
        switch self {
        case let .deleteEveryone(message): return "everyone-\(message.id)"
        case let .deleteForMe(message): return "me-\(message.id)"
        }
    }
}

/// Media picked in the composer, waiting in the compose sheet (M6-UX).
/// On iPhone (compact width) an open conversation owns the whole screen: the
/// bottom tab bar is hidden while a thread is pushed and returns on pop.
/// On iPad the tab bar is the top bar and stays visible alongside the thread.
private struct HideTabBarInCompactWidth: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        if horizontalSizeClass == .compact {
            content.toolbar(.hidden, for: .tabBar)
        } else {
            content
        }
    }
}

struct PendingMedia: Identifiable {
    let id = UUID()
    let convID: String
    let data: Data
    let mimeType: String
    let name: String
    let preview: UIImage?
    var durationMs: Int? = nil
    var isVideo: Bool = false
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
                    Spacer(minLength: 0)
                    if let preview = media.preview {
                        ZStack {
                            Image(uiImage: preview)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.xl, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: Theme.Radius.xl, style: .continuous)
                                        .strokeBorder(Palette.separator, lineWidth: 0.75)
                                )
                            if media.isVideo {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 22, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 60, height: 60)
                                    .glassSurface(in: Circle(), interactive: true)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if media.isVideo {
                                Text(VoiceNoteRecorder.durationLabel(TimeInterval(media.durationMs ?? 0) / 1000))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, Theme.Space.sm)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(.black.opacity(0.5)))
                                    .padding(Theme.Space.sm)
                            }
                        }
                        .padding(.horizontal, Theme.Space.md)
                    } else {
                        EmptyStateView(
                            icon: media.isVideo ? "video.fill" : "photo.fill",
                            title: media.isVideo ? "Video ready" : "Attachment ready",
                            detail: "This media type will be sent as-is."
                        )
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, Theme.Space.md)
            }
            .navigationTitle(media.isVideo ? "Send video" : "Send photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(Palette.onAccent)
                            .frame(width: 34, height: 34)
                            .background(Palette.accent, in: Circle())
                    }
                    .accessibilityLabel("Send")
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: Theme.Space.sm) {
                    TextField("Add a caption…", text: $caption, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($captionFocused)
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                }
                .glassSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.bubble, style: .continuous))
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.sm)
            }
        }
    }

    private func send() {
        onSend(caption.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// The trust story at the top of every thread — one quiet row, plain words.
struct E2ENoticeRow: View {
    let peerAlias: String
    var isGroup: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text(isGroup
                ? "End-to-end encrypted. Only members of \(peerAlias) can read this."
                : "End-to-end encrypted. Only you and \(peerAlias) can read this.")
                .font(.caption)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, 6)
        .background(Palette.surface.opacity(0.85), in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.separator, lineWidth: 0.75))
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Space.xxs)
        .accessibilityElement(children: .combine)
    }
}

/// Centered day marker between message groups.
struct DateSeparator: View {
    let message: Message

    var body: some View {
        Text(Self.formatter.string(from: Date(timeIntervalSince1970: message.ts / 1000)))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, Theme.Space.sm + 2)
            .padding(.vertical, 5)
            .background(Palette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.separator, lineWidth: 0.75))
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Messages from \(Self.formatter.string(from: Date(timeIntervalSince1970: message.ts / 1000)))")
    }

    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
}

/// Local notice line (disappearing timer changes): small, centered, quiet.
struct SystemNoticeRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Palette.textSecondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xxs)
            .frame(maxWidth: .infinity)
    }
}

/// Gap divider: a skipped ratchet position between rows.
struct GapDividerRow: View {
    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            line
            Text("Some messages may be missing")
                .font(.caption)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
            line
        }
        .padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Some messages may be missing")
    }

    private var line: some View {
        Rectangle()
            .fill(Palette.separatorStrong)
            .frame(height: 0.5)
            .frame(maxWidth: .infinity)
    }
}

/// A message's parent for the quoted strip inside a bubble.
struct QuotedReply: Equatable {
    let senderLabel: String
    let snippet: String
}

/// Actions a bubble offers via its long-press menu.
struct MessageActions {
    var reply: () -> Void
    var react: () -> Void
    var copy: () -> Void
    var edit: () -> Void
    var deleteForEveryone: () -> Void
    var deleteForMe: () -> Void
    var toggleReaction: (String) -> Void
}

struct ReactionSummary: Identifiable, Equatable {
    let emoji: String
    let count: Int
    let isMine: Bool
    var id: String { emoji }
}

/// Position of a bubble inside a same-sender run: drives the soft corner
/// radii (tight inside the group, round at the ends) — the modern chat shape.
enum BubblePosition {
    case single, first, middle, last

    var joinsPrevious: Bool {
        switch self {
        case .middle, .last: return true
        case .single, .first: return false
        }
    }

    var joinsNext: Bool {
        switch self {
        case .first, .middle: return true
        case .single, .last: return false
        }
    }
}

/// One message. Outgoing: verdigris bubble, right. Incoming: surface bubble,
/// left. Attachments render as images/files once fetched; failed outgoing
/// bubbles stay red with tap-to-retry. Bubbles in a tight run share corners.
struct MessageBubble: View {
    @EnvironmentObject private var blob: BlobService

    let message: Message
    let isOutgoing: Bool
    var position: BubblePosition = .single
    let peerAlias: String
    let peerBundle: IdentityPublicBundle?
    /// Sender display name for incoming group bubbles (nil in 1:1 threads).
    var senderName: String? = nil
    var reply: QuotedReply? = nil
    var reactions: [ReactionSummary] = []
    var actions: MessageActions? = nil
    var onOpenImage: ((URL, String) -> Void)? = nil
    var onOpenVideo: ((URL, String) -> Void)? = nil
    /// Set on failed outgoing messages — tap the bubble to retry.
    var onRetry: (() -> Void)? = nil
    /// Set on ended-call rows — tap the pill to call back.
    var onCallBack: (() -> Void)? = nil

    var body: some View {
        // Ended calls render as centered rows, not bubbles (M6).
        if message.kind == .callLog {
            CallLogRow(
                log: message.callLog ?? CallLog(video: false, state: .failed, durationMs: 0),
                isOutgoing: isOutgoing,
                onCallBack: onCallBack
            )
        } else {
            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 0) {
                bubbleRow
                if !isTombstone, !reactions.isEmpty {
                    reactionRow
                        .padding(.top, -10)
                        .padding(isOutgoing ? .trailing : .leading, Theme.Space.xs)
                }
            }
            .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
        }
    }

    private var isTombstone: Bool {
        message.deletedAt != nil
    }

    private var isFailed: Bool {
        isOutgoing && message.deliveryState == .failed
    }

    private var bubbleFill: Color {
        if isTombstone { return Palette.surface }
        if isFailed { return Palette.unreachableSoft }
        return isOutgoing ? Palette.bubbleOutgoing : Palette.bubbleIncoming
    }

    private var primaryTextColor: Color {
        if isFailed { return Palette.unreachable }
        return isOutgoing ? Palette.bubbleOutgoingText : Palette.textPrimary
    }

    private var secondaryTextColor: Color {
        if isFailed { return Palette.unreachable.opacity(0.85) }
        return isOutgoing ? Palette.bubbleOutgoingText.opacity(0.8) : Palette.textSecondary
    }

    private var footerTextColor: Color {
        if isFailed { return Palette.unreachable.opacity(0.85) }
        return isOutgoing ? Palette.bubbleOutgoingText.opacity(0.8) : Palette.textTertiary
    }

    /// Soft, slightly asymmetric bubble shape: the outer corners on joined
    /// edges tighten; a lone bubble is a full rounded pill-like square.
    private var bubbleShape: UnevenRoundedRectangle {
        let round = Theme.Radius.bubble
        let joined = Theme.Radius.bubbleJoined
        if isOutgoing {
            return UnevenRoundedRectangle(
                topLeadingRadius: round,
                bottomLeadingRadius: round,
                bottomTrailingRadius: position.joinsNext ? joined : (position.joinsPrevious ? joined : round),
                topTrailingRadius: position.joinsPrevious ? joined : round,
                style: .continuous
            )
        } else {
            return UnevenRoundedRectangle(
                topLeadingRadius: position.joinsPrevious ? joined : round,
                bottomLeadingRadius: position.joinsNext ? joined : (position.joinsPrevious ? joined : round),
                bottomTrailingRadius: round,
                topTrailingRadius: round,
                style: .continuous
            )
        }
    }

    private var bubbleRow: some View {
        HStack(alignment: .bottom, spacing: Theme.Space.xs) {
            if isOutgoing { Spacer(minLength: Theme.Space.xl * 2) }

            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 4) {
                bubble
                if isFailed {
                    Button {
                        onRetry?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2.weight(.bold))
                            Text("Not sent · Tap to retry")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(Palette.unreachable)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Not sent. Retry sending")
                }
            }

            if !isOutgoing { Spacer(minLength: Theme.Space.xl * 2) }
        }
    }

    private var bubble: some View {
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 2) {
            if isTombstone {
                HStack(spacing: 5) {
                    Image(systemName: "trash")
                        .font(.caption2.weight(.semibold))
                    Text("This message was deleted")
                        .font(.callout.italic())
                }
                .foregroundStyle(Palette.textSecondary)
                .accessibilityLabel("This message was deleted")
                Text(timeString)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Palette.textTertiary)
            } else {
                if let senderName, !isOutgoing {
                    Text(senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .lineLimit(1)
                }
                if let reply {
                    replyQuote(reply)
                }
                content
                footer
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, isTombstone ? Theme.Space.xs + 2 : Theme.Space.xs + 2)
        .background(bubbleFill, in: bubbleShape)
        .overlay {
            if isTombstone {
                bubbleShape.strokeBorder(Palette.separatorStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            } else if !isOutgoing {
                // Hairline lifts incoming bubbles off the canvas without shadow noise.
                bubbleShape.strokeBorder(Palette.bubbleIncomingStroke, lineWidth: 0.75)
            } else if isFailed {
                bubbleShape.strokeBorder(Palette.unreachable.opacity(0.35), lineWidth: 0.75)
            }
        }
        .contentShape(bubbleShape)
        .contextMenu { bubbleMenu }
        .accessibilityHint(isFailed ? "Double-tap to retry sending" : "")
    }

    @ViewBuilder
    private var content: some View {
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
                    .foregroundStyle(primaryTextColor)
                    .textSelection(.enabled)
                    .padding(.top, 2)
            }
        } else if let text = message.text, !text.isEmpty {
            Text(text)
                .foregroundStyle(primaryTextColor)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var footer: some View {
        // One compact line: time + the honest delivery glyph ladder.
        if isOutgoing, let state = message.deliveryState {
            HStack(spacing: 4) {
                Text(timeText)
                    .font(.caption2.monospacedDigit())
                if let icon = state.icon {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .foregroundStyle(footerTextColor)
            .padding(.top, 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(state.label ?? "") at \(timeText)")
        } else {
            Text(timeText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(footerTextColor)
                .padding(.top, 1)
        }
    }

    private func replyQuote(_ reply: QuotedReply) -> some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.75) : Palette.accent)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(reply.senderLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.accent)
                Text(reply.snippet)
                    .font(.caption)
                    .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.8) : Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, 5)
        }
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                .fill(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.15) : Palette.surfaceSunken)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Reply to \(reply.senderLabel): \(reply.snippet)")
    }

    private var reactionRow: some View {
        ReactionFlowLayout(spacing: 4, lineSpacing: 4) {
            ForEach(reactions) { summary in
                Button {
                    actions?.toggleReaction(summary.emoji)
                } label: {
                    HStack(spacing: 3) {
                        Text(summary.emoji)
                            .font(.caption)
                        if summary.count > 1 {
                            Text("\(summary.count)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(summary.isMine ? Palette.accent : Palette.textSecondary)
                        }
                    }
                    .padding(.horizontal, summary.count > 1 ? Theme.Space.xs : 7)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(summary.isMine ? Palette.accentSoft : Palette.surface)
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            summary.isMine ? Palette.accent.opacity(0.4) : Palette.separatorStrong,
                            lineWidth: 0.75
                        )
                    )
                    .shadow(color: Palette.shadow.opacity(0.5), radius: 3, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(summary.emoji) reaction, \(summary.count)")
                .accessibilityHint(summary.isMine ? "Double-tap to remove your reaction" : "Double-tap to react")
            }
        }
        .frame(maxWidth: 260, alignment: isOutgoing ? .trailing : .leading)
    }

    @ViewBuilder
    private var bubbleMenu: some View {
        if isTombstone {
            Button(role: .destructive) {
                actions?.deleteForMe()
            } label: {
                Label("Delete for me", systemImage: "trash")
            }
        } else {
            Button {
                actions?.reply()
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            Button {
                actions?.react()
            } label: {
                Label("React", systemImage: "face.smiling")
            }
            if let text = message.text, !text.isEmpty {
                Button {
                    actions?.copy()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            if message.isOutgoing, message.kind == .text {
                Button {
                    actions?.edit()
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
            }
            if message.isOutgoing {
                Button(role: .destructive) {
                    actions?.deleteForEveryone()
                } label: {
                    Label("Delete for everyone", systemImage: "trash")
                }
            }
            Button(role: .destructive) {
                actions?.deleteForMe()
            } label: {
                Label("Delete for me", systemImage: "trash.slash")
            }
        }
    }

    // MARK: - Attachments

    private func isImage(_ meta: AttachmentMeta) -> Bool {
        meta.mimeType.lowercased().hasPrefix("image/")
    }

    private func isVideo(_ meta: AttachmentMeta) -> Bool {
        meta.mimeType.lowercased().hasPrefix("video/")
    }

    private func isVoiceNote(_ meta: AttachmentMeta) -> Bool {
        meta.mimeType.lowercased().hasPrefix("audio/")
    }

    private func videoDurationLabel(_ meta: AttachmentMeta) -> String {
        VoiceNoteRecorder.durationLabel(TimeInterval(meta.durationMs ?? 0) / 1000)
    }

    /// Video attachments: a media card in the bubble. Downloaded → tap plays;
    /// otherwise tap downloads first (the spinner replaces the glyph).
    private func videoCard(_ meta: AttachmentMeta, downloaded: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                .fill(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.16) : Palette.surfaceSunken)
            Image(systemName: "play.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.accent)
                .frame(width: 44, height: 44)
                .background(
                    Circle().fill(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.18) : Palette.surface)
                )
                .overlay(Circle().strokeBorder(Palette.separator, lineWidth: 0.75))
            VStack {
                Spacer()
                HStack {
                    Text(videoDurationLabel(meta))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, Theme.Space.xs)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.black.opacity(0.45)))
                    Spacer()
                    if downloaded {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(Palette.bubbleOutgoingText.opacity(0.85))
                    } else {
                        Text("Tap to download")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.9) : Palette.textSecondary)
                    }
                }
                .padding(Theme.Space.xs)
            }
        }
        .frame(width: 208, height: 124)
    }

    private func localAttachmentURL(_ meta: AttachmentMeta) -> URL? {
        let url = BlobService.localURL(for: meta.blobID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func fetchAttachment(_ meta: AttachmentMeta) {
        // Group attachments carry a random content key; the sender bundle is
        // only needed for legacy pairwise-key attachments.
        Task { _ = await blob.fetchAndStore(meta, peer: peerBundle) }
    }

    private enum FileCardState {
        case downloaded, remote, failed
    }

    @ViewBuilder
    private func attachmentContent(_ meta: AttachmentMeta) -> some View {
        if isVoiceNote(meta) {
            VoiceNoteBubble(
                messageID: message.id,
                meta: meta,
                isOutgoing: isOutgoing,
                localURL: localAttachmentURL(meta),
                failed: blob.failures.contains(meta.blobID),
                onDownload: { fetchAttachment(meta) }
            )
        } else if let url = localAttachmentURL(meta) {
            if isVideo(meta) {
                Button {
                    onOpenVideo?(url, meta.name)
                } label: {
                    videoCard(meta, downloaded: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Video, \(meta.name), \(videoDurationLabel(meta))")
                .accessibilityHint("Plays the video")
            } else if isImage(meta) {
                Button {
                    onOpenImage?(url, meta.name)
                } label: {
                    if let thumbnail = ImageAttachment.thumbnail(at: url, maxPixelSize: 560) {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 248)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    } else {
                        fileCard(meta, state: .downloaded)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Photo, \(meta.name)")
                .accessibilityHint("Opens the photo")
            } else {
                ShareLink(item: url) {
                    fileCard(meta, state: .downloaded)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("File, \(meta.name)")
            }
        } else if blob.failures.contains(meta.blobID) {
            Button {
                if isOutgoing, isFailed {
                    onRetry?()
                } else {
                    fetchAttachment(meta)
                }
            } label: {
                if isVideo(meta) {
                    videoCard(meta, downloaded: false)
                } else if isImage(meta) {
                    Label("Couldn't fetch", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.unreachable)
                } else {
                    fileCard(meta, state: .failed)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isVoiceNote(meta) ? "Voice note" : isVideo(meta) ? "Video" : isImage(meta) ? "Photo" : "File"), \(meta.name), couldn't fetch")
        } else {
            Button {
                if isOutgoing, isFailed {
                    onRetry?()
                } else {
                    fetchAttachment(meta)
                }
            } label: {
                if isVideo(meta) {
                    videoCard(meta, downloaded: false)
                } else if isImage(meta) {
                    HStack(spacing: Theme.Space.xs) {
                        ProgressView()
                            .tint(isOutgoing ? Palette.bubbleOutgoingText : Palette.accent)
                        Text(meta.name)
                            .font(.caption)
                            .foregroundStyle(secondaryTextColor)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                } else {
                    fileCard(meta, state: .remote)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isVideo(meta) ? "Video" : isImage(meta) ? "Photo" : "File"), \(meta.name)")
            .accessibilityHint(isImage(meta) ? "Downloading" : "Download file")
        }
    }

    private func fileCard(_ meta: AttachmentMeta, state: FileCardState) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "doc.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.accent)
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.sm + 1, style: .continuous)
                        .fill(isOutgoing ? Palette.bubbleOutgoingText.opacity(0.16) : Palette.accentSoft)
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(meta.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(primaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(ImageAttachment.formattedSize(meta.size))
                        .font(.caption2)
                        .foregroundStyle(footerTextColor)
                    switch state {
                    case .downloaded:
                        EmptyView()
                    case .remote:
                        Text("· Tap to download")
                            .font(.caption2)
                            .foregroundStyle(footerTextColor)
                    case .failed:
                        Text("· Couldn't fetch")
                            .font(.caption2)
                            .foregroundStyle(isOutgoing ? Palette.bubbleOutgoingText : Palette.unreachable)
                    }
                }
            }
        }
        .padding(.vertical, 1)
    }

    // MARK: - Time

    private var timeString: String {
        let date = Date(timeIntervalSince1970: message.ts / 1000)
        return date.formatted(date: .omitted, time: .shortened)
    }

    private var timeText: String {
        message.editedAt != nil ? "\(timeString) · edited" : timeString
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

/// Wrapping pill row for reactions (left-to-right, wraps at the proposed width).
struct ReactionFlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widestRow: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widestRow = max(widestRow, x - spacing)
        }
        return CGSize(width: min(widestRow, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                proposal: ProposedViewSize(size)
            )
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Horizontal picker shown after "React": six large emoji in a floating glass
/// capsule, tap to send/toggle.
struct ReactionPicker: View {
    let emojis: [String]
    let selected: String?
    let onPick: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture(perform: onDismiss)
                .accessibilityHidden(true)
            HStack(spacing: 2) {
                ForEach(emojis, id: \.self) { emoji in
                    Button {
                        onPick(emoji)
                    } label: {
                        Text(emoji)
                            .font(.system(size: 27))
                            .frame(minWidth: 44, minHeight: 44)
                            .background(
                                Circle().fill(emoji == selected ? Palette.accentSoft : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("React with \(emoji)")
                }
            }
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, 6)
            .glassSurface(in: Capsule())
        }
    }
}

/// Three-dot typing indicator in a soft incoming-style bubble.
/// Reduce Motion keeps the dots still — meaning carries, motion doesn't.
struct TypingIndicator: View {
    let alias: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(Palette.textTertiary)
                    .frame(width: 6, height: 6)
                    .offset(y: phase && !reduceMotion ? -2.5 : 0)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1.0)
                            .repeatForever()
                            .delay(Double(index) * 0.12),
                        value: phase
                    )
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm + 2)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: Theme.Radius.bubble,
                bottomLeadingRadius: Theme.Radius.bubbleJoined,
                bottomTrailingRadius: Theme.Radius.bubble,
                topTrailingRadius: Theme.Radius.bubble,
                style: .continuous
            )
            .fill(Palette.surface)
        )
        .overlay(
            UnevenRoundedRectangle(
                topLeadingRadius: Theme.Radius.bubble,
                bottomLeadingRadius: Theme.Radius.bubbleJoined,
                bottomTrailingRadius: Theme.Radius.bubble,
                topTrailingRadius: Theme.Radius.bubble,
                style: .continuous
            )
            .strokeBorder(Palette.bubbleIncomingStroke, lineWidth: 0.75)
        )
        .onAppear { phase = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(alias) is typing")
    }
}

/// Reply context strip data above the composer.
struct ReplyPreview {
    let title: String
    let snippet: String
}

/// Floating glass composer: one unified container, attachment button on the
/// left, growing text field, and a mic that becomes send when there is text.
/// iOS 26+ adds a progressive blur where scroll content meets system bars and
/// edge insets. Both edges are disabled: the top is clipped by the solid chat
/// toolbar, and the bottom uses our own opacity fade (ChatBottomFadeMask) so
/// messages dissolve cleanly instead of blurring under the composer glass.
private struct ChatScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .scrollEdgeEffectHidden(true)
        } else {
            content
        }
    }
}

/// Opacity fade at the bottom of the thread: messages approaching the composer
/// dissolve into the wallpaper instead of staying crisp until the glass
/// blurs them. The last message at rest sits above this band.
private struct ChatBottomFadeMask: View {
    var body: some View {
        VStack(spacing: 0) {
            Color.black
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 56)
        }
        .allowsHitTesting(false)
    }
}

struct Composer: View {
    @Binding var draft: String
    let reply: ReplyPreview?
    let onCancelReply: () -> Void
    let onSend: (String) -> Void
    let onTyping: () -> Void
    let onMediaPicked: (PhotosPickerItem) -> Void
    let onPickFile: () -> Void
    let onVoiceNote: () -> Void
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotosPicker = false
    @FocusState private var focused: Bool

    private var hasText: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            if let reply {
                replyStrip(reply)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            HStack(alignment: .bottom, spacing: Theme.Space.xs) {
                Menu {
                    Button {
                        showPhotosPicker = true
                    } label: {
                        Label("Photos & videos", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        onVoiceNote()
                    } label: {
                        Label("Voice note", systemImage: "waveform")
                    }
                    Button {
                        onPickFile()
                    } label: {
                        Label("File…", systemImage: "doc")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 36, height: 36)
                        .background(Palette.accentSoft, in: Circle())
                }
                .accessibilityLabel("Add attachment")

                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($focused)
                    .font(.body)
                    .foregroundStyle(Palette.textPrimary)
                    .padding(.vertical, 8)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .onChange(of: draft) { _, newValue in
                        if !newValue.isEmpty { onTyping() }
                    }

                Group {
                    if hasText {
                        Button(action: send) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(Palette.onAccent)
                                .frame(width: 36, height: 36)
                                .background(Palette.accent, in: Circle())
                        }
                        .accessibilityLabel("Send")
                        .transition(.scale.combined(with: .opacity))
                    } else {
                        Button(action: onVoiceNote) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                                .frame(width: 36, height: 36)
                                .background(Palette.accentSoft, in: Circle())
                        }
                        .accessibilityLabel("Record voice note")
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(Theme.Motion.quickSpring, value: hasText)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .glassSurface(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .photosPicker(isPresented: $showPhotosPicker, selection: $photoItem, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            onMediaPicked(item)
        }
    }

    private func replyStrip(_ reply: ReplyPreview) -> some View {
        HStack(spacing: Theme.Space.xs) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Palette.accent)
                .frame(width: 3)
                .frame(maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(reply.title)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.accent)
                Text(reply.snippet)
                    .font(.caption)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: onCancelReply) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(minWidth: 28, minHeight: 28)
                    .background(Palette.surfaceSunken, in: Circle())
            }
            .accessibilityLabel("Cancel reply")
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, Theme.Space.xs)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Palette.separator, lineWidth: 0.75)
        )
        .shadow(color: Palette.shadow, radius: 10, y: 3)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onSend(text)
    }
}
