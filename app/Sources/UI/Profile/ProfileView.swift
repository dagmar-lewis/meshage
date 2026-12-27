import MeshCore
import SwiftUI
import UIKit

/// One shared attachment in a profile's media grid / file / voice list.
struct ProfileMediaItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case image
        case video
        case voice
        case file
    }

    let messageID: String
    let meta: AttachmentMeta
    let date: Date
    let isOutgoing: Bool
    let kind: Kind

    var id: String { messageID }

    var category: ProfileMediaFilter {
        switch kind {
        case .image, .video: return .media
        case .voice: return .voice
        case .file: return .files
        }
    }

    /// Build the shared-media list from a conversation's rows: live
    /// attachments only (tombstoned/deleted rows excluded), classified by
    /// MIME type, newest first, sent and received together.
    static func items(from messages: [Message]) -> [ProfileMediaItem] {
        messages.compactMap { message -> ProfileMediaItem? in
            guard message.kind == .attachment,
                  message.deletedAt == nil,
                  !(message.isOutgoing && message.deliveryState == .failed),
                  let meta = message.attachmentMeta else { return nil }
            let mime = meta.mimeType.lowercased()
            let kind: ProfileMediaItem.Kind
            if mime.hasPrefix("image/") {
                kind = .image
            } else if mime.hasPrefix("video/") {
                kind = .video
            } else if mime.hasPrefix("audio/") {
                kind = .voice
            } else {
                kind = .file
            }
            return ProfileMediaItem(
                messageID: message.id,
                meta: meta,
                date: Date(timeIntervalSince1970: message.ts / 1000),
                isOutgoing: message.isOutgoing,
                kind: kind
            )
        }
        .sorted { $0.date > $1.date }
    }
}

enum ProfileMediaFilter: String, CaseIterable, Identifiable {
    case media
    case files
    case voice

    var id: String { rawValue }

    var title: String {
        switch self {
        case .media: return "Media"
        case .files: return "Files"
        case .voice: return "Voice"
        }
    }
}

/// Contact / account profile: identity header, quick actions, bio, shared
/// media sent & received, reachability, verification and block controls.
/// Pushed when tapping the contact's name in a chat, or from Contacts.
struct ProfileView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    @EnvironmentObject private var calls: CallService
    @EnvironmentObject private var blob: BlobService

    let routingID: String
    /// From a chat thread: the exact conversation row, so settings and shared
    /// media do not depend on a secondary peer-id lookup.
    var conversationID: String? = nil
    /// From a chat thread: "Message" pops back to the existing thread.
    /// Nil (Contacts): "Message" pushes the thread.
    var onMessage: (() -> Void)? = nil

    @State private var filter: ProfileMediaFilter = .media
    @State private var showVerify = false
    @State private var confirmBlock = false
    @State private var isReporting = false
    @State private var reportNote: String?
    @State private var openChat = false
    @State private var showChatSettings = false
    /// Debug/verification hook: `-debug.openChatSettings` opens chat settings
    /// once (paired with the chat's profile launch hook).
    @State private var didHandleDebugChatSettings = false
    @State private var viewingImage: AttachmentPreview?
    @State private var viewingVideo: AttachmentPreview?
    @State private var opening: Set<String> = []
    @State private var openError: String?

    private var contact: Contact? {
        store.contact(routingID: routingID)
    }

    private var conversation: Conversation? {
        if let conversationID {
            return store.conversation(id: conversationID)
        }
        return store.conversation(peerRoutingID: routingID)
    }

    var body: some View {
        Group {
            if let contact {
                content(contact)
            } else {
                EmptyStateView(
                    icon: "person.slash",
                    title: "Contact not found",
                    detail: "This contact was removed."
                )
                .background(Palette.background)
            }
        }
        .navigationTitle(contact?.displayName ?? "Profile")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ProfileTabBarHiding())
    }

    // MARK: Content

    private func content(_ contact: Contact) -> some View {
        let conversation = self.conversation
        let items = mediaItems(conversation: conversation)
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                hero(contact)
                actions(contact, conversation: conversation)
                if let conversation {
                    chatSettingsEntry(conversation)
                }
                sharedMediaSection(items, peerBundle: contact.identity)
                identitySection(contact)
                safetySection(contact)
                privacyFooter(contact)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.xs)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        .onAppear {
            guard !didHandleDebugChatSettings,
                  ProcessInfo.processInfo.arguments.contains("-debug.openChatSettings"),
                  conversation != nil else { return }
            didHandleDebugChatSettings = true
            showChatSettings = true
        }
        .sheet(isPresented: $showVerify) {
            VerifyView(routingID: routingID)
        }
        .confirmationDialog(
            "Block \(contact.displayName)?",
            isPresented: $confirmBlock,
            titleVisibility: .visible
        ) {
            Button(contact.isBlocked ? "Unblock" : "Block", role: .destructive) {
                messages.setBlocked(!contact.isBlocked, routingID: contact.routingID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Blocked contacts cannot reach you at all — no messages, no notifications.")
        }
        .navigationDestination(isPresented: $openChat) {
            if let conv = self.conversation {
                ChatView(conversationID: conv.id)
            }
        }
        .navigationDestination(isPresented: $showChatSettings) {
            if let conv = self.conversation {
                ChatSettingsView(conversationID: conv.id) {
                    if let onMessage {
                        onMessage()
                    } else {
                        showChatSettings = false
                    }
                }
            }
        }
        .fullScreenCover(item: $viewingImage) { preview in
            ImageViewer(url: preview.url, name: preview.name)
        }
        .fullScreenCover(item: $viewingVideo) { preview in
            VideoPlayerView(url: preview.url, name: preview.name)
        }
        .alert(
            "Couldn't open attachment",
            isPresented: Binding(
                get: { openError != nil },
                set: { if !$0 { openError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { openError = nil }
        } message: {
            Text(openError ?? "")
        }
    }

    // MARK: Hero

    private func hero(_ contact: Contact) -> some View {
        let bio = contact.bio?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cardName = contact.customAlias?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? contact.alias
            : nil
        return VStack(spacing: Theme.Space.sm) {
            AvatarView(alias: contact.alias, size: 96, seed: contact.routingID)
                .accessibilityLabel("Avatar for \(contact.displayName)")
            VStack(spacing: 4) {
                Text(contact.displayName)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Palette.textPrimary)
                    .multilineTextAlignment(.center)
                if let cardName, cardName != contact.displayName {
                    Text(cardName)
                        .font(.footnote)
                        .foregroundStyle(Palette.textTertiary)
                }
                if let bio, !bio.isEmpty {
                    Text(bio)
                        .font(.subheadline)
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.top, 2)
                } else {
                    Text("No bio yet")
                        .font(.subheadline)
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.top, 2)
                }
            }
            HStack(spacing: Theme.Space.xs) {
                if contact.isBlocked {
                    StatusChip(text: "Blocked", systemImage: "hand.raised.fill", tint: Palette.unreachable)
                }
                if contact.verifiedAt > 0 {
                    StatusChip(text: "Verified in person", systemImage: "checkmark.seal.fill", tint: Palette.accent)
                } else {
                    StatusChip(text: "Not verified yet", systemImage: "questionmark.seal", tint: Palette.relayed)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Space.xs)
    }

    // MARK: Actions

    private func actions(_ contact: Contact, conversation: Conversation?) -> some View {
        let callable = conversation != nil && !contact.isBlocked && calls.currentCall == nil
        let messageable = conversation != nil && !contact.isBlocked
        return HStack(spacing: 0) {
            ProfileActionButton(
                title: "Message",
                systemImage: "bubble.left.fill",
                disabled: !messageable
            ) {
                if let onMessage {
                    onMessage()
                } else {
                    openChat = true
                }
            }
            Rectangle()
                .fill(Palette.separator)
                .frame(width: 0.75, height: 38)
            ProfileActionButton(
                title: "Call",
                systemImage: "phone.fill",
                disabled: !callable
            ) {
                guard let conversation else { return }
                calls.startCall(convID: conversation.id, video: false)
            }
            Rectangle()
                .fill(Palette.separator)
                .frame(width: 0.75, height: 38)
            ProfileActionButton(
                title: "Video",
                systemImage: "video.fill",
                disabled: !callable
            ) {
                guard let conversation else { return }
                calls.startCall(convID: conversation.id, video: true)
            }
        }
        .padding(.vertical, 4)
        .cardSurface(radius: Theme.Radius.lg)
        .accessibilityElement(children: .contain)
    }

    // MARK: Chat settings

    private func chatSettingsEntry(_ conversation: Conversation) -> some View {
        let summary = chatSettingsSummary(conversation)
        return Button {
            showChatSettings = true
        } label: {
            SettingsRow(
                icon: "gearshape",
                title: "Chat settings",
                subtitle: summary
            )
        }
        .buttonStyle(RowButtonStyle())
        .cardSurface(radius: Theme.Radius.lg)
        .accessibilityLabel("Chat settings. \(summary)")
        .accessibilityHint("Notifications, pin, disappearing messages, wallpaper and chat data")
    }

    private func chatSettingsSummary(_ conversation: Conversation) -> String {
        var parts: [String] = []
        if conversation.isMuted { parts.append("Muted") }
        if conversation.isPinned { parts.append("Pinned") }
        if conversation.disappearSeconds > 0 {
            parts.append("Disappearing \(ChatSettingsView.disappearTitle(seconds: conversation.disappearSeconds).lowercased())")
        }
        return parts.isEmpty ? "Notifications, pin, disappearing, wallpaper" : parts.joined(separator: " · ")
    }

    // MARK: Shared media

    private func mediaItems(conversation: Conversation?) -> [ProfileMediaItem] {
        guard let conversation else { return [] }
        let source = store.messagesByConv[conversation.id] ?? store.messages(in: conversation.id)
        return ProfileMediaItem.items(from: source)
    }

    private func sharedMediaSection(_ items: [ProfileMediaItem], peerBundle: IdentityPublicBundle?) -> some View {
        let counts = Dictionary(grouping: items, by: \.category).mapValues(\.count)
        let filtered = items.filter { $0.category == filter }
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            sectionLabel("Shared media")
            if items.isEmpty {
                emptyCard(
                    icon: "photo.on.rectangle.angled",
                    title: "Nothing shared yet",
                    detail: "Photos, videos, files and voice notes you send or receive in this chat will appear here."
                )
            } else {
                filterBar(counts: counts)
                switch filter {
                case .media:
                    let media = filtered
                    if media.isEmpty {
                        emptyCard(
                            icon: "photo.on.rectangle.angled",
                            title: "No photos or videos",
                            detail: "Photos and videos shared in this chat will appear here."
                        )
                    } else {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3),
                            spacing: 6
                        ) {
                            ForEach(media) { item in
                                mediaTile(item, peerBundle: peerBundle)
                            }
                        }
                    }
                case .files:
                    let files = filtered
                    if files.isEmpty {
                        emptyCard(
                            icon: "doc",
                            title: "No files shared",
                            detail: "Documents shared in this chat will appear here."
                        )
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(files.enumerated()), id: \.element.id) { index, item in
                                if index > 0 { Hairline(inset: Theme.Space.md + 40 + Theme.Space.sm) }
                                fileRow(item, peerBundle: peerBundle)
                            }
                        }
                        .padding(.vertical, 4)
                        .cardSurface(radius: Theme.Radius.lg)
                    }
                case .voice:
                    let voices = filtered
                    if voices.isEmpty {
                        emptyCard(
                            icon: "waveform",
                            title: "No voice notes",
                            detail: "Voice notes shared in this chat will appear here."
                        )
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(voices.enumerated()), id: \.element.id) { index, item in
                                if index > 0 { Hairline(inset: Theme.Space.md + 40 + Theme.Space.sm) }
                                ProfileVoiceRow(
                                    item: item,
                                    isBusy: opening.contains(item.id),
                                    isFailed: blob.failures.contains(item.meta.blobID),
                                    onToggle: { toggleVoice(item, peerBundle: peerBundle) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                        .cardSurface(radius: Theme.Radius.lg)
                    }
                }
            }
        }
    }

    private func filterBar(counts: [ProfileMediaFilter: Int]) -> some View {
        HStack(spacing: Theme.Space.xs) {
            ForEach(ProfileMediaFilter.allCases) { option in
                let selected = filter == option
                let count = counts[option] ?? 0
                Button {
                    withAnimation(Theme.Motion.quickFade) { filter = option }
                    Haptics.selection()
                } label: {
                    HStack(spacing: 5) {
                        Text(option.title)
                            .font(.subheadline.weight(.semibold))
                        Text("\(count)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                selected ? Palette.onAccent.opacity(0.18) : Palette.surfaceSunken,
                                in: Capsule()
                            )
                    }
                    .foregroundStyle(selected ? Palette.onAccent : Palette.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        selected ? Palette.accent : Palette.surface,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            selected ? Color.clear : Palette.separator,
                            lineWidth: 0.75
                        )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(option.title), \(count) items")
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
            Spacer(minLength: 0)
        }
    }

    private func mediaTile(_ item: ProfileMediaItem, peerBundle: IdentityPublicBundle?) -> some View {
        let local = localURL(item.meta)
        let failed = blob.failures.contains(item.meta.blobID)
        let busy = opening.contains(item.id) || (item.kind == .image && local == nil && !failed)
        return Button {
            openMedia(item, peerBundle: peerBundle)
        } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    ZStack {
                        if item.kind == .image, let url = local,
                           let thumb = ImageAttachment.thumbnail(at: url, maxPixelSize: 360) {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Palette.surfaceSunken
                            if failed {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.title3)
                                    .foregroundStyle(Palette.unreachable)
                            } else if busy {
                                ProgressView()
                                    .tint(Palette.accent)
                            } else if item.kind == .video {
                                Image(systemName: "play.fill")
                                    .font(.title2.weight(.semibold))
                                    .foregroundStyle(Palette.accent)
                                    .frame(width: 38, height: 38)
                                    .background(Palette.accentSoft, in: Circle())
                            } else {
                                Image(systemName: "photo")
                                    .font(.title3)
                                    .foregroundStyle(Palette.textTertiary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }
                .overlay(alignment: .topLeading) {
                    directionBadge(item.isOutgoing)
                        .padding(6)
                }
                .overlay(alignment: .bottomTrailing) {
                    if item.kind == .video, let ms = item.meta.durationMs, ms > 0 {
                        Text(VoiceNoteRecorder.durationLabel(TimeInterval(ms) / 1000))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Palette.separator, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mediaAccessibilityLabel(item))
        .accessibilityHint(item.kind == .image ? "Opens the photo" : "Plays the video")
        .task(id: item.messageID) {
            // Fetch image thumbnails when their tile appears so the gallery
            // fills in; videos/files/voice download only on demand.
            guard item.kind == .image,
                  localURL(item.meta) == nil,
                  !blob.failures.contains(item.meta.blobID),
                  let peerBundle else { return }
            _ = await blob.fetchAndStore(item.meta, peer: peerBundle)
        }
    }

    private func directionBadge(_ outgoing: Bool) -> some View {
        Image(systemName: outgoing ? "arrow.up.right" : "arrow.down.left")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(.black.opacity(0.48), in: Circle())
            .accessibilityHidden(true)
    }

    private func mediaAccessibilityLabel(_ item: ProfileMediaItem) -> String {
        let what = switch item.kind {
        case .image: "Photo"
        case .video: "Video"
        default: "Media"
        }
        let direction = item.isOutgoing ? "sent" : "received"
        return "\(what), \(item.meta.name), \(direction) \(item.date.formatted(date: .abbreviated, time: .shortened))"
    }

    private func fileRow(_ item: ProfileMediaItem, peerBundle: IdentityPublicBundle?) -> some View {
        let local = localURL(item.meta)
        let failed = blob.failures.contains(item.meta.blobID)
        let busy = opening.contains(item.id)
        return HStack(spacing: Theme.Space.sm) {
            IconTile(systemImage: "doc.fill", size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.meta.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(item.isOutgoing ? "Sent" : "Received") · \(item.date.formatted(date: .abbreviated, time: .shortened)) · \(ImageAttachment.formattedSize(item.meta.size))")
                    .font(.caption)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Space.sm)
            if let local {
                ShareLink(item: local) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 38, height: 38)
                        .background(Palette.accentSoft, in: Circle())
                }
                .accessibilityLabel("Share \(item.meta.name)")
            } else if failed {
                Button {
                    _ = Task { await fetchAttachment(item, peerBundle: peerBundle) }
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.unreachable)
                        .frame(width: 38, height: 38)
                        .background(Palette.unreachableSoft, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry download of \(item.meta.name)")
            } else if busy {
                ProgressView()
                    .tint(Palette.accent)
                    .frame(width: 38, height: 38)
            } else {
                Button {
                    _ = Task { await fetchAttachment(item, peerBundle: peerBundle) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 38, height: 38)
                        .background(Palette.accentSoft, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Download \(item.meta.name)")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
    }

    private func localURL(_ meta: AttachmentMeta) -> URL? {
        let url = BlobService.localURL(for: meta.blobID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func openMedia(_ item: ProfileMediaItem, peerBundle: IdentityPublicBundle?) {
        if let url = localURL(item.meta) {
            present(item, url: url)
            return
        }
        guard !opening.contains(item.id) else { return }
        opening.insert(item.id)
        Task { @MainActor in
            let url = await fetchAttachment(item, peerBundle: peerBundle)
            opening.remove(item.id)
            guard let url else {
                openError = "Couldn't download \(item.meta.name). Check your connection and try again."
                return
            }
            if item.kind == .image || item.kind == .video {
                present(item, url: url)
            }
        }
    }

    @discardableResult
    private func fetchAttachment(_ item: ProfileMediaItem, peerBundle: IdentityPublicBundle?) async -> URL? {
        guard let peerBundle else { return nil }
        return await blob.fetchAndStore(item.meta, peer: peerBundle)
    }

    private func present(_ item: ProfileMediaItem, url: URL) {
        switch item.kind {
        case .image:
            viewingImage = AttachmentPreview(url: url, name: item.meta.name)
        case .video:
            viewingVideo = AttachmentPreview(url: url, name: item.meta.name)
        default:
            break
        }
    }

    private func toggleVoice(_ item: ProfileMediaItem, peerBundle: IdentityPublicBundle?) {
        if let url = localURL(item.meta) {
            VoiceNotePlayer.shared.toggle(messageID: item.id, url: url)
            return
        }
        guard !opening.contains(item.id) else { return }
        opening.insert(item.id)
        Task { @MainActor in
            let url = await fetchAttachment(item, peerBundle: peerBundle)
            opening.remove(item.id)
            guard let url else {
                openError = "Couldn't download \(item.meta.name). Check your connection and try again."
                return
            }
            VoiceNotePlayer.shared.toggle(messageID: item.id, url: url)
        }
    }

    // MARK: Identity & safety

    private func identitySection(_ contact: Contact) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            sectionLabel("Identity")
            IdentityRibbon(
                fingerprint: contact.identity?.displayFingerprint ?? "",
                state: contact.verifiedAt > 0 ? .verified : .unverified
            )
            Button {
                showVerify = true
            } label: {
                Label(
                    contact.verifiedAt > 0 ? "Review safety number" : "Verify safety number",
                    systemImage: "checkmark.seal"
                )
            }
            .buttonStyle(SecondaryButtonStyle())

            if !contact.endpoints.isEmpty || contact.lastGood != nil {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    sectionLabel("Reachability hints")
                    VStack(spacing: Theme.Space.sm) {
                        ForEach(contact.endpoints, id: \.displayString) { endpoint in
                            HStack(alignment: .firstTextBaseline) {
                                Text(endpoint.kind.label)
                                    .font(.subheadline)
                                    .foregroundStyle(Palette.textPrimary)
                                Spacer(minLength: Theme.Space.sm)
                                Text("\(endpoint.host):\(endpoint.port)")
                                    .font(Theme.Mono.font(.footnote, weight: .medium))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        if let lastGood = contact.lastGood {
                            if !contact.endpoints.isEmpty { Hairline() }
                            LabeledRow(label: "Last connected", value: "\(lastGood.kind.label) · \(lastGood.host)")
                                .font(.subheadline)
                        }
                    }
                    .padding(Theme.Space.md)
                    .cardSurface(radius: Theme.Radius.lg)
                }
                .padding(.top, Theme.Space.xs)
            }
        }
    }

    private func safetySection(_ contact: Contact) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            sectionLabel("Safety")
            Button(role: .destructive) {
                confirmBlock = true
            } label: {
                Label(
                    contact.isBlocked ? "Unblock contact" : "Block contact",
                    systemImage: "hand.raised.fill"
                )
            }
            .buttonStyle(SecondaryButtonStyle(tint: Palette.destructive))
            Text(
                contact.isBlocked
                    ? "Unblock this contact to message or call them again."
                    : "Blocked contacts cannot reach you at all — no messages, no notifications."
            )
            .font(.footnote)
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, Theme.Space.xs)

            // App Store 1.2: signed abuse report to the relay operator. The
            // report carries only routing id + envelope ids (no message text).
            Button {
                guard !isReporting else { return }
                isReporting = true
                Task { @MainActor in
                    let ok = await messages.reportAbuse(routingID: contact.routingID)
                    isReporting = false
                    reportNote = ok
                        ? "Report sent to your relay operator."
                        : "Couldn't send the report — connect to your relay and try again."
                    Haptics.selection()
                }
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    if isReporting { ProgressView() }
                    Label("Report to relay operator", systemImage: "exclamationmark.bubble")
                }
            }
            .buttonStyle(SecondaryButtonStyle(tint: Palette.textSecondary))
            .disabled(isReporting)
            if let reportNote {
                Text(reportNote)
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)
            } else {
                Text("Sends the relay operator this identity and the ids of messages they sent you. Message content is never included.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)
            }
        }
    }

    private func privacyFooter(_ contact: Contact) -> some View {
        Label(
            "Messages and media in this chat are end-to-end encrypted. Only you and \(contact.displayName) can read them.",
            systemImage: "lock.fill"
        )
        .font(.footnote)
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.top, Theme.Space.xs)
    }

    private func emptyCard(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: Theme.Space.xs) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Palette.textTertiary)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Space.lg)
        .padding(.horizontal, Theme.Space.md)
        .cardSurface(radius: Theme.Radius.lg)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.9)
            .foregroundStyle(Palette.textTertiary)
            .padding(.horizontal, Theme.Space.xs)
    }
}

// MARK: - Pieces

private struct ProfileActionButton: View {
    let title: String
    let systemImage: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(disabled ? Palette.textTertiary : Palette.accent)
                    .frame(width: 42, height: 42)
                    .background(
                        disabled ? Palette.surfaceSunken : Palette.accentSoft,
                        in: Circle()
                    )
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(disabled ? Palette.textTertiary : Palette.textPrimary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.xs + 2)
        }
        .buttonStyle(RowButtonStyle())
        .disabled(disabled)
        .accessibilityLabel(title)
    }
}

private struct ProfileVoiceRow: View {
    let item: ProfileMediaItem
    let isBusy: Bool
    let isFailed: Bool
    let onToggle: () -> Void

    @ObservedObject private var player = VoiceNotePlayer.shared

    private var isPlaying: Bool { player.playingMessageID == item.id }

    private var durationText: String {
        if let ms = item.meta.durationMs, ms > 0 {
            return VoiceNoteRecorder.durationLabel(TimeInterval(ms) / 1000)
        }
        return item.meta.name
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: Theme.Space.sm) {
                Group {
                    if isFailed {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Palette.unreachable)
                    } else if isBusy {
                        ProgressView().tint(Palette.accent)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(Palette.accent)
                    }
                }
                .font(.footnote.weight(.bold))
                .frame(width: 38, height: 38)
                .background(Palette.accentSoft, in: Circle())

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                        Text("Voice note")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Palette.textPrimary)
                        Text(durationText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Text("\(item.isOutgoing ? "Sent" : "Received") · \(item.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(Palette.textSecondary)
                    if isPlaying {
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Palette.separator)
                                Capsule()
                                    .fill(Palette.accent)
                                    .frame(width: max(2, proxy.size.width * CGFloat(player.progress)))
                            }
                        }
                        .frame(height: 3)
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle())
        .accessibilityLabel("Voice note, \(item.isOutgoing ? "sent" : "received") \(item.date.formatted(date: .abbreviated, time: .shortened)), \(durationText)")
        .accessibilityHint(isPlaying ? "Pauses" : "Plays")
    }
}

struct ProfileTabBarHiding: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        if horizontalSizeClass == .compact {
            content.toolbar(.hidden, for: .tabBar)
        } else {
            content
        }
    }
}
