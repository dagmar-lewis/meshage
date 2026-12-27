import MeshCore
import SwiftUI

/// The Calls tab: recent voice/video call history, grouped by day, with
/// tap-to-call-back and a contact picker for starting a new call. History is
/// local-only (each ended call writes a `.callLog` row into its thread); the
/// relay never sees call history.
struct CallsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var calls: CallService

    @State private var path: [String] = []
    @State private var showPicker = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if sections.isEmpty {
                    emptyCalls
                } else {
                    callList
                }
            }
            .background(Palette.background)
            .navigationTitle("Calls")
            .navigationDestination(for: String.self) { convID in
                if store.conversation(id: convID) != nil {
                    ChatView(conversationID: convID)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPicker = true
                    } label: {
                        Image(systemName: "phone.badge.plus")
                    }
                    .accessibilityLabel("Start a call")
                    .disabled(calls.currentCall != nil)
                }
            }
            .sheet(isPresented: $showPicker) {
                CallContactPickerView { convID, video in
                    showPicker = false
                    // Let the sheet dismiss before CallKit/full-screen cover
                    // takes over the presentation.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        calls.startCall(convID: convID, video: video)
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(Theme.Radius.sheet)
            }
        }
    }

    // MARK: Empty state

    private var emptyCalls: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Theme.Space.xl)
            EmptyStateView(
                icon: "phone.fill",
                title: "No calls yet",
                detail: "Call a contact from their chat, or start one here. Calls go directly when you share a network, and through your relay when you're apart."
            )
            Button {
                showPicker = true
            } label: {
                Label("Start a call", systemImage: "phone.badge.plus")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(calls.currentCall != nil)
            .padding(.horizontal, Theme.Space.xl)
            .padding(.bottom, Theme.Space.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: List

    private var callList: some View {
        List {
            ForEach(sections) { section in
                Section {
                    ForEach(section.entries) { entry in
                        CallHistoryRow(
                            entry: entry,
                            onCall: { calls.startCall(convID: entry.conversationID, video: entry.log.video) },
                            onCallVideo: { calls.startCall(convID: entry.conversationID, video: true) },
                            onMessage: { path.append(entry.conversationID) },
                            onDelete: { store.deleteCallLog(id: entry.messageID) }
                        )
                        .listRowInsets(EdgeInsets(top: 0, leading: Theme.Space.md, bottom: 0, trailing: Theme.Space.md))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                path.append(entry.conversationID)
                            } label: {
                                Label("Message", systemImage: "bubble.left")
                            }
                            .tint(Palette.accent)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.deleteCallLog(id: entry.messageID)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text(section.title.uppercased())
                        .font(.caption.weight(.semibold))
                        .tracking(0.9)
                        .foregroundStyle(Palette.textTertiary)
                        .textCase(nil)
                        .padding(.horizontal, Theme.Space.xs)
                        .padding(.top, Theme.Space.xs)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .contentMargins(.top, Theme.Space.xxs, for: .scrollContent)
        .disabled(calls.currentCall != nil)
    }

    private var sections: [CallDaySection] {
        let calendar = Calendar.current
        var grouped: [Date: [CallHistoryEntry]] = [:]
        for message in store.callHistory {
            guard let log = message.callLog,
                  let conversation = store.conversation(id: message.conv) else { continue }
            // Blocked contacts stay hidden from the call list (their
            // conversations cannot place calls anyway).
            if store.contact(routingID: conversation.peerRoutingID)?.isBlocked == true { continue }
            let date = Date(timeIntervalSince1970: message.ts / 1000)
            let day = calendar.startOfDay(for: date)
            let entry = CallHistoryEntry(
                messageID: message.id,
                conversationID: conversation.id,
                peerRoutingID: conversation.peerRoutingID,
                peerName: store.contact(routingID: conversation.peerRoutingID)?.displayName ?? conversation.title,
                log: log,
                isOutgoing: message.isOutgoing,
                date: date
            )
            grouped[day, default: []].append(entry)
        }
        return grouped.keys.sorted(by: >).map { day in
            CallDaySection(day: day, entries: grouped[day] ?? [])
        }
    }
}

/// One call-history row ready for display.
struct CallHistoryEntry: Identifiable, Equatable {
    let messageID: String
    let conversationID: String
    let peerRoutingID: String
    let peerName: String
    let log: CallLog
    let isOutgoing: Bool
    let date: Date

    var id: String { messageID }

    var summary: String {
        switch log.state {
        case .completed:
            let direction = isOutgoing ? "Outgoing call" : "Incoming call"
            return "\(direction) · \(log.durationText)"
        case .missed:
            return "Missed call"
        case .declined:
            return "Declined"
        case .unavailable:
            return "No answer"
        case .failed:
            return "Call failed"
        }
    }

    var statusSymbol: String {
        switch log.state {
        case .completed:
            return isOutgoing ? "phone.arrow.up.right.fill" : "phone.arrow.down.left.fill"
        case .missed, .declined:
            return "phone.down.fill"
        case .unavailable, .failed:
            return "exclamationmark.circle.fill"
        }
    }

    var isBad: Bool {
        switch log.state {
        case .completed: return false
        case .missed, .declined, .unavailable, .failed: return true
        }
    }
}

private struct CallDaySection: Identifiable {
    let day: Date
    let entries: [CallHistoryEntry]
    var id: Date { day }

    var title: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        if calendar.component(.year, from: day) == calendar.component(.year, from: Date()) {
            return day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        }
        return day.formatted(.dateTime.year().month(.abbreviated).day())
    }
}

private struct CallHistoryRow: View {
    let entry: CallHistoryEntry
    let onCall: () -> Void
    let onCallVideo: () -> Void
    let onMessage: () -> Void
    let onDelete: () -> Void

    @EnvironmentObject private var calls: CallService

    private var tint: Color { entry.isBad ? Palette.unreachable : Palette.accent }

    var body: some View {
        Button(action: onCall) {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                AvatarView(alias: entry.peerName, size: 48, seed: entry.peerRoutingID)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: entry.log.video ? "video.fill" : entry.statusSymbol)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(entry.isBad ? Palette.onAccent : Palette.onAccent)
                            .frame(width: 20, height: 20)
                            .background(tint, in: Circle())
                            .overlay(Circle().strokeBorder(Palette.background, lineWidth: 2))
                            .offset(x: 3, y: 3)
                    }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Theme.Space.xs) {
                        Text(entry.peerName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                        if entry.log.video {
                            Image(systemName: "video.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Palette.textTertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    HStack(spacing: 5) {
                        Image(systemName: entry.statusSymbol)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tint)
                            .accessibilityHidden(true)
                        Text(entry.summary)
                            .font(.subheadline)
                            .foregroundStyle(entry.isBad ? Palette.unreachable : Palette.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Theme.Space.sm)

                VStack(alignment: .trailing, spacing: Theme.Space.xs) {
                    Text(entry.date.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Palette.textTertiary)
                    Image(systemName: entry.log.video ? "video.fill" : "phone.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 34, height: 34)
                        .background(Palette.accentSoft, in: Circle())
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, Theme.Space.sm + 1)
            .overlay(alignment: .bottom) {
                Hairline(inset: 48 + Theme.Space.md)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle())
        .disabled(calls.currentCall != nil)
        .contextMenu {
            Button(action: onCall) {
                Label("Call", systemImage: "phone.fill")
            }
            Button(action: onCallVideo) {
                Label("Video call", systemImage: "video.fill")
            }
            Button(action: onMessage) {
                Label("Message", systemImage: "bubble.left.fill")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("Delete from history", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(entry.peerName), \(entry.summary), \(entry.date.formatted(date: .abbreviated, time: .shortened))"))
        .accessibilityHint("Calls back")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Video call", onCallVideo)
        .accessibilityAction(named: "Message", onMessage)
        .accessibilityAction(named: "Delete from history", onDelete)
    }
}

/// Sheet for starting a call from the Calls tab: choose a contact, then place
/// a voice or video call. Only unblocked contacts with a conversation appear.
struct CallContactPickerView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var calls: CallService
    @Environment(\.dismiss) private var dismiss
    let onCall: (_ convID: String, _ video: Bool) -> Void

    private var contacts: [Contact] {
        store.contacts
            .filter { !$0.isBlocked && store.conversation(peerRoutingID: $0.routingID) != nil }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            Group {
                if contacts.isEmpty {
                    EmptyStateView(
                        icon: "person.2",
                        title: "No contacts yet",
                        detail: "Add someone from the Contacts tab, then you can call them from here or from your chat."
                    )
                } else {
                    List {
                        ForEach(contacts, id: \.routingID) { contact in
                            if let conversation = store.conversation(peerRoutingID: contact.routingID) {
                                HStack(spacing: Theme.Space.md) {
                                    AvatarView(alias: contact.alias, size: 44, seed: contact.routingID)
                                    Text(contact.displayName)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(Palette.textPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: Theme.Space.sm)
                                    Button {
                                        onCall(conversation.id, false)
                                    } label: {
                                        Image(systemName: "phone.fill")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(Palette.accent)
                                            .frame(width: 38, height: 38)
                                            .background(Palette.accentSoft, in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(calls.currentCall != nil)
                                    .accessibilityLabel("Call \(contact.displayName)")
                                    Button {
                                        onCall(conversation.id, true)
                                    } label: {
                                        Image(systemName: "video.fill")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(Palette.accent)
                                            .frame(width: 38, height: 38)
                                            .background(Palette.accentSoft, in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(calls.currentCall != nil)
                                    .accessibilityLabel("Video call \(contact.displayName)")
                                }
                                .padding(.vertical, Theme.Space.xxs)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(Palette.background)
                }
            }
            .background(Palette.background)
            .navigationTitle("Start a call")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
