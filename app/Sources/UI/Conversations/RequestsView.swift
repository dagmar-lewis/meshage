import SwiftUI

/// Message requests — messages from people who aren't contacts yet, grouped
/// per sender. Nothing is marked read, ignored or blocked on their side except
/// a block, which the relay enforces; the copy says so plainly.
struct RequestsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    /// Sender awaiting block confirmation (nil = no dialog).
    @State private var blockTarget: String?

    var body: some View {
        Group {
            if store.pendingRequests.isEmpty {
                EmptyStateView(
                    icon: "person.crop.circle.badge.questionmark",
                    title: "No requests",
                    detail: "Messages from people who aren't in your contacts will wait here."
                )
            } else {
                ScrollView {
                    VStack(spacing: Theme.Space.sm) {
                        ForEach(groups) { group in
                            RequestCard(
                                group: group,
                                onAccept: {
                                    let sender = group.routingID
                                    Task { await messages.acceptRequests(from: sender) }
                                },
                                onDelete: { messages.declineRequests(from: group.routingID) },
                                onBlock: { blockTarget = group.routingID }
                            )
                        }

                        Label(
                            "People outside your contacts can send one message that waits here. They can't tell whether you read, ignored, or blocked it.",
                            systemImage: "lock.fill"
                        )
                        .font(.footnote)
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, Theme.Space.xs)
                        .padding(.top, Theme.Space.xs)
                    }
                    .padding(Theme.Space.md)
                    .frame(maxWidth: Theme.Layout.contentMaxWidth)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .background(Palette.background)
        .navigationTitle("Message requests")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Block this sender?",
            isPresented: blockDialogShown,
            titleVisibility: .visible,
            presenting: blockTarget
        ) { routingID in
            Button("Block", role: .destructive) {
                messages.blockRequests(from: routingID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Their messages will be dropped before they reach this device.")
        }
    }

    private var blockDialogShown: Binding<Bool> {
        Binding(
            get: { blockTarget != nil },
            set: { if !$0 { blockTarget = nil } }
        )
    }

    /// One group per sender, in the order `pendingRequests` (ts ascending)
    /// first saw them; requests inside a group stay in ts order.
    private var groups: [RequestGroup] {
        var order: [String] = []
        var bySender: [String: [MessageRequest]] = [:]
        for request in store.pendingRequests {
            if bySender[request.senderRoutingID] == nil {
                order.append(request.senderRoutingID)
            }
            bySender[request.senderRoutingID, default: []].append(request)
        }
        return order.map { RequestGroup(routingID: $0, requests: bySender[$0] ?? []) }
    }
}

private struct RequestGroup: Identifiable {
    let routingID: String
    let requests: [MessageRequest]
    var id: String { routingID }
}

private struct RequestCard: View {
    let group: RequestGroup
    let onAccept: () -> Void
    let onDelete: () -> Void
    let onBlock: () -> Void

    private var latest: MessageRequest? { group.requests.last }

    private var senderLabel: String {
        String(group.routingID.prefix(6))
    }

    private var preview: String {
        let text = latest?.preview.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Attachment" : text
    }

    private var relativeTime: String? {
        guard let ts = latest?.ts, ts > 0 else { return nil }
        let date = Date(timeIntervalSince1970: ts / 1000)
        return date.formatted(.relative(presentation: .named))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .top, spacing: Theme.Space.md) {
                senderBadge

                VStack(alignment: .leading, spacing: 3) {
                    Text(preview)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: Theme.Space.xs) {
                        Text("Wants to message you")
                            .font(.subheadline)
                            .foregroundStyle(Palette.textSecondary)
                        if let relativeTime {
                            Text("· \(relativeTime)")
                                .font(.subheadline)
                                .foregroundStyle(Palette.textTertiary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(headerAccessibilityLabel)

            HStack(spacing: Theme.Space.xs) {
                Button(action: onAccept) {
                    Text("Accept")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityLabel("Accept message request from \(senderLabel)")

                Button(action: onDelete) {
                    Text("Delete")
                }
                .buttonStyle(SecondaryButtonStyle(tint: Palette.textSecondary))
                .accessibilityLabel("Delete message request from \(senderLabel)")

                Button(action: onBlock) {
                    Text("Block")
                }
                .buttonStyle(SecondaryButtonStyle(tint: Palette.destructive))
                .accessibilityLabel("Block \(senderLabel)")
            }
        }
        .padding(Theme.Space.md)
        .cardSurface(radius: Theme.Radius.card)
    }

    private var senderBadge: some View {
        let tint = Palette.avatarTint(for: group.routingID)
        return Text(senderLabel)
            .font(Theme.Mono.font(.footnote, weight: .semibold))
            .foregroundStyle(tint.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: 48, height: 48)
            .background(tint.fill, in: Circle())
            .overlay(Circle().strokeBorder(tint.ink.opacity(0.10), lineWidth: 0.75))
            .accessibilityHidden(true)
    }

    private var headerAccessibilityLabel: String {
        var label = "\(senderLabel), \(preview), wants to message you"
        if let relativeTime { label += ", \(relativeTime)" }
        return label
    }
}
