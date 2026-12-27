import MeshCore
import Foundation
import GRDB
import OSLog

/// One per-member copy of a group message ready to commit with its parent
/// message in a single transaction.
struct GroupFanoutDraft {
    /// Envelope id of this member's copy (unique per recipient).
    var envelopeID: String
    var memberRoutingID: String
    /// The pairwise 1:1 conversation row holding this member's ratchet.
    var memberConvID: String
    /// Seq allocated on that pairwise ratchet.
    var seq: Int
    /// The chain key the body was sealed with (base64).
    var nextChain: String
    /// Sealed wire bytes for the outbox retry path.
    var envelopeData: Data
}

/// Fan-out groups + local message search (M4, rich messages).
extension ChatStore {

    // MARK: Group conversations

    /// Create a new fan-out group conversation locally. `members` should include
    /// the creator (self); `members` is capped at 20 (PLAN §6/§13).
    @discardableResult
    func createGroup(name: String, members: [GroupMember]) -> Conversation? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !members.isEmpty else { return nil }
        let now = Date().timeIntervalSince1970
        var conversation = Conversation(
            id: UUID().uuidString,
            peerRoutingID: "",
            title: String(trimmed.prefix(64)),
            isGroup: true,
            lastMessageAt: now,
            unreadCount: 0,
            recvSeqWatermark: 0,
            sendSeq: 0,
            sendChain: nil,
            recvChain: nil,
            createdAt: now,
            groupID: UUID().uuidString.lowercased(),
            groupRevision: 1
        )
        conversation.groupMembers = Array(members.prefix(GroupLimits.maxMembers))
        do {
            try database.dbWriter.write { db in
                var saved = conversation
                try saved.save(db)
            }
            return conversation
        } catch {
            Logger(subsystem: "app.meshage", category: "store")
                .error("createGroup failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func groupConversation(groupID: String) -> Conversation? {
        guard !groupID.isEmpty else { return nil }
        return try? database.dbWriter.read { db in
            try Conversation.filter { $0.groupID == groupID }.fetchOne(db)
        }
    }

    /// Apply a `group-info` payload from a peer (or from ourselves on rename).
    /// Revisions are monotonic: older state is ignored. Returns the group
    /// conversation, whether it was newly created, and whether anything changed.
    @discardableResult
    func applyGroupInfo(
        _ info: GroupInfoPayload, senderRoutingID: String, ts: Double
    ) -> (conversation: Conversation, created: Bool, changed: Bool)? {
        guard !info.id.isEmpty, !info.members.isEmpty else { return nil }
        let members: [GroupMember] = info.members.compactMap { member in
            guard let identity = member.identity, let fp = identity.fingerprint else { return nil }
            return GroupMember(
                routingID: fp.hexString,
                alias: member.alias,
                bundle: identity.base64,
                relay: member.relay,
                devices: member.devices
            )
        }
        guard !members.isEmpty else { return nil }
        let name = String(info.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))

        var result: (Conversation, Bool, Bool)?
        _ = try? database.dbWriter.write { db in
            if var existing = try Conversation.filter { $0.groupID == info.id }.fetchOne(db) {
                guard info.revision > existing.groupRevision else {
                    result = (existing, false, false)
                    return
                }
                if !name.isEmpty { existing.title = name }
                existing.groupRevision = info.revision
                existing.groupMembers = Array(members.prefix(GroupLimits.maxMembers))
                existing.lastMessageAt = max(existing.lastMessageAt, ts / 1000)
                try existing.save(db)
                result = (existing, false, true)
            } else {
                let now = Date().timeIntervalSince1970
                var conversation = Conversation(
                    id: UUID().uuidString,
                    peerRoutingID: "",
                    title: name.isEmpty ? "Group" : name,
                    isGroup: true,
                    lastMessageAt: ts / 1000 > 0 ? ts / 1000 : now,
                    unreadCount: 0,
                    recvSeqWatermark: 0,
                    sendSeq: 0,
                    sendChain: nil,
                    recvChain: nil,
                    createdAt: now,
                    groupID: info.id,
                    groupRevision: info.revision
                )
                conversation.groupMembers = Array(members.prefix(GroupLimits.maxMembers))
                try conversation.save(db)
                result = (conversation, true, true)
            }
        }
        return result
    }

    /// The pairwise ratchet row for a group-only member (not a contact). A
    /// hidden 1:1 conversation holds the seq/chain state without cluttering
    /// the chat list.
    @discardableResult
    func ensureRatchetConversation(peerRoutingID: String) -> Conversation? {
        if let existing = conversation(peerRoutingID: peerRoutingID) { return existing }
        var hidden = Conversation(
            id: UUID().uuidString,
            peerRoutingID: peerRoutingID,
            title: "",
            isGroup: false,
            lastMessageAt: 0,
            unreadCount: 0,
            recvSeqWatermark: 0,
            sendSeq: 0,
            sendChain: nil,
            recvChain: nil,
            createdAt: Date().timeIntervalSince1970,
            isHidden: true
        )
        do {
            try database.dbWriter.write { db in
                var saved = hidden
                try saved.save(db)
            }
            return hidden
        } catch {
            return nil
        }
    }

    /// A Contact-shaped view of a group member for routing/receipts, even when
    /// the member is not in the user's contact list.
    func memberContact(routingID: String, in conversation: Conversation) -> Contact? {
        if let contact = contact(routingID: routingID) { return contact }
        guard let member = conversation.member(routingID: routingID) else { return nil }
        return Contact(
            routingID: member.routingID,
            bundle: member.bundle,
            alias: member.alias,
            relayURL: member.relay,
            endpointsJSON: "[]",
            tailscaleInvite: nil,
            isBlocked: false,
            addedAt: 0
        )
    }

    /// Look up a member across every group conversation (used for senders who
    /// are not contacts but belong to a shared group).
    func memberContact(routingID: String) -> Contact? {
        if let contact = contact(routingID: routingID) { return contact }
        let groups = (try? database.dbWriter.read { db in
            try Conversation.filter { $0.isGroup == true }.fetchAll(db)
        }) ?? []
        for group in groups {
            if let member = group.member(routingID: routingID) {
                return Contact(
                    routingID: member.routingID,
                    bundle: member.bundle,
                    alias: member.alias,
                    relayURL: member.relay,
                    endpointsJSON: "[]",
                    tailscaleInvite: nil,
                    isBlocked: false,
                    addedAt: 0
                )
            }
        }
        return nil
    }

    /// Display name for a sender inside a group: the member's alias, falling
    /// back to a local contact rename, then a short routing id.
    func memberAlias(routingID: String, in conversation: Conversation) -> String {
        if let contact = contact(routingID: routingID) { return contact.displayName }
        if let member = conversation.member(routingID: routingID) { return member.alias }
        if routingID.isEmpty { return "Meshage" }
        return String(routingID.prefix(8))
    }

    /// Whether `routingID` is a member of any group this device knows.
    func isKnownGroupMember(routingID: String) -> Bool {
        let groups = (try? database.dbWriter.read { db in
            try Conversation.filter { $0.isGroup == true }.fetchAll(db)
        }) ?? []
        return groups.contains { $0.member(routingID: routingID) != nil }
    }

    // MARK: Group fan-out persistence

    /// Commit a group message together with every member copy: the message row
    /// in the group thread, each member's advanced pairwise send chain, the
    /// outbox rows (keyed by the per-member envelope id) and the fan-out map.
    func commitGroupFanout(
        convID: String,
        message: Message,
        drafts: [GroupFanoutDraft],
        replacingPlaceholder placeholderID: String? = nil
    ) {
        let now = Date().timeIntervalSince1970
        do {
            try database.dbWriter.write { db in
                guard var group = try Conversation.fetchOne(db, key: convID) else { return }
                group.lastMessageAt = max(group.lastMessageAt, message.ts / 1000)
                try group.save(db)
                var saved = message
                try saved.save(db)
                if let placeholderID {
                    _ = try Message.filter { $0.id == placeholderID }.deleteAll(db)
                }
                for draft in drafts {
                    if var peerConv = try Conversation.fetchOne(db, key: draft.memberConvID) {
                        peerConv.sendSeq = max(peerConv.sendSeq, draft.seq)
                        peerConv.sendChain = draft.nextChain
                        try peerConv.save(db)
                    }
                    var outbox = OutboxItem(
                        messageID: draft.envelopeID,
                        conv: convID,
                        attempts: 0,
                        nextRetryAt: 0,
                        lastError: nil,
                        envelopeData: draft.envelopeData
                    )
                    try outbox.save(db)
                    var fanout = GroupFanout(
                        envelopeID: draft.envelopeID,
                        messageID: message.id,
                        conv: convID,
                        memberRoutingID: draft.memberRoutingID,
                        state: MessageDeliveryState.sending.rawValue,
                        createdAt: now
                    )
                    try fanout.save(db)
                }
            }
        } catch {
            Logger(subsystem: "app.meshage", category: "store")
                .error("commitGroupFanout failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Commit a group control payload (reaction/edit/delete/disappear/rename):
    /// no bubble row, but every member copy still owns a ratchet step, an
    /// outbox row and a fan-out row (messageID "").
    func commitGroupControlFanout(convID: String, drafts: [GroupFanoutDraft]) {
        let now = Date().timeIntervalSince1970
        do {
            try database.dbWriter.write { db in
                for draft in drafts {
                    if var peerConv = try Conversation.fetchOne(db, key: draft.memberConvID) {
                        peerConv.sendSeq = max(peerConv.sendSeq, draft.seq)
                        peerConv.sendChain = draft.nextChain
                        try peerConv.save(db)
                    }
                    var outbox = OutboxItem(
                        messageID: draft.envelopeID,
                        conv: convID,
                        attempts: 0,
                        nextRetryAt: 0,
                        lastError: nil,
                        envelopeData: draft.envelopeData
                    )
                    try outbox.save(db)
                    var fanout = GroupFanout(
                        envelopeID: draft.envelopeID,
                        messageID: "",
                        conv: convID,
                        memberRoutingID: draft.memberRoutingID,
                        state: MessageDeliveryState.sending.rawValue,
                        createdAt: now
                    )
                    try fanout.save(db)
                }
            }
        } catch {
            Logger(subsystem: "app.meshage", category: "store")
                .error("commitGroupControlFanout failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func groupFanout(envelopeID: String) -> GroupFanout? {
        try? database.dbWriter.read { db in
            try GroupFanout.fetchOne(db, key: envelopeID)
        }
    }

    func groupFanouts(messageID: String) -> [GroupFanout] {
        guard !messageID.isEmpty else { return [] }
        return (try? database.dbWriter.read { db in
            try GroupFanout.filter { $0.messageID == messageID }.fetchAll(db)
        }) ?? []
    }

    /// Update one member copy's state; returns the parent message id ("" for
    /// control payloads) when the row existed.
    @discardableResult
    func markGroupFanout(envelopeID: String, state: MessageDeliveryState) -> String? {
        try? database.dbWriter.write { db -> String? in
            guard var fanout = try GroupFanout.fetchOne(db, key: envelopeID) else { return nil }
            if fanout.state != MessageDeliveryState.read.rawValue {
                fanout.state = state.rawValue
                try fanout.save(db)
            }
            return fanout.messageID
        } ?? nil
    }

    /// Recompute a group message's aggregate delivery state from its member
    /// copies: any failed copy marks the message failed (tap-to-retry shows);
    /// all copies accepted marks it sent; any receipt advances to delivered/read.
    func recomputeGroupMessageState(messageID: String) {
        guard !messageID.isEmpty else { return }
        _ = try? database.dbWriter.write { db in
            guard var message = try Message.fetchOne(db, key: messageID), message.direction == "out" else { return }
            let rows = try GroupFanout.filter { $0.messageID == messageID }.fetchAll(db)
            guard !rows.isEmpty else { return }
            let states = rows.map(\.state)
            if states.contains(MessageDeliveryState.failed.rawValue) {
                message.state = MessageDeliveryState.failed.rawValue
            } else if states.contains(MessageDeliveryState.read.rawValue) {
                message.state = MessageDeliveryState.read.rawValue
            } else if states.contains(MessageDeliveryState.delivered.rawValue) {
                message.state = MessageDeliveryState.delivered.rawValue
            } else if states.allSatisfy({ [MessageDeliveryState.sent.rawValue, MessageDeliveryState.delivered.rawValue, MessageDeliveryState.read.rawValue].contains($0) }) {
                if message.state != MessageDeliveryState.read.rawValue,
                   message.state != MessageDeliveryState.delivered.rawValue {
                    message.state = MessageDeliveryState.sent.rawValue
                }
            }
            try message.save(db)
        }
    }

    /// A delivered/read receipt arrived for one or more group copies (named by
    /// their per-member envelope ids). Advances each copy and its parent message.
    func applyGroupReceipts(envelopeIDs: [String], state: MessageDeliveryState) {
        guard !envelopeIDs.isEmpty else { return }
        var parents = Set<String>()
        _ = try? database.dbWriter.write { db in
            for envelopeID in envelopeIDs {
                guard var fanout = try GroupFanout.fetchOne(db, key: envelopeID) else { continue }
                if fanout.state == MessageDeliveryState.read.rawValue { continue }
                if state == .delivered || state == .read {
                    fanout.state = state.rawValue
                    try fanout.save(db)
                    if !fanout.messageID.isEmpty { parents.insert(fanout.messageID) }
                }
            }
        }
        for parent in parents {
            recomputeGroupMessageState(messageID: parent)
        }
    }

    /// Every incoming message's wire envelope id in a group thread, keyed by
    /// the **device** that sent it — the ids a read receipt must name on that
    /// device. Legacy rows have `wireID == nil` → message id; legacy senders
    /// have no separate device id → account routing id.
    func groupIncomingWireIDs(convID: String) -> [(deviceRoutingID: String, wireID: String)] {
        let rows = (try? database.dbWriter.write { db -> [Message] in
            let unread = try Message
                .filter { $0.conv == convID && $0.direction == "in" && $0.state == MessageDeliveryState.delivered.rawValue }
                .fetchAll(db)
            for var message in unread {
                message.state = MessageDeliveryState.read.rawValue
                try message.save(db)
            }
            return unread
        }) ?? []
        return rows.compactMap { row in
            guard let wire = row.wireID ?? ((row.kind == .text || row.kind == .attachment) ? row.id : nil) else { return nil }
            return (row.receiptDeviceRoutingID, wire)
        }
    }

    /// Delete a group's local thread and conversation row (leave group).
    func leaveGroup(convID: String) {
        _ = try? database.dbWriter.write { db in
            _ = try GroupFanout.filter { $0.conv == convID }.deleteAll(db)
            _ = try OutboxItem.filter { $0.conv == convID }.deleteAll(db)
            _ = try Reaction.filter(sql: "messageID IN (SELECT id FROM message WHERE conv = ?)", arguments: [convID]).deleteAll(db)
            _ = try Message.filter { $0.conv == convID }.deleteAll(db)
            _ = try Conversation.filter { $0.id == convID }.deleteAll(db)
        }
    }

    /// Re-arm a parked outbox row (group fan-out copy that hard-failed) so the
    /// next drain resends its identical sealed bytes.
    func resetOutbox(messageID: String) {
        _ = try? database.dbWriter.write { db in
            guard var item = try OutboxItem.fetchOne(db, key: messageID) else { return }
            item.attempts = 0
            item.nextRetryAt = 0
            item.lastError = nil
            try item.save(db)
        }
    }

    // MARK: Local full-text search

    /// Case-insensitive substring search across this device's message history
    /// (text bodies and attachment names), newest first. Local only — nothing
    /// leaves the device and the database is never sent anywhere.
    func searchMessages(query: String, limit: Int = 40) -> [Message] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let escaped = needle
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"
        return (try? database.dbWriter.read { db in
            try Message.fetchAll(
                db,
                sql: """
                    SELECT * FROM message
                    WHERE (text LIKE ? ESCAPE '\\' OR attachmentJSON LIKE ? ESCAPE '\\')
                      AND kind IN ('text', 'attachment')
                      AND deletedAt IS NULL
                    ORDER BY ts DESC
                    LIMIT ?
                    """,
                arguments: [pattern, pattern, limit]
            )
        }) ?? []
    }
}

/// Fan-out group limits (PLAN §6/§13: sender-key MVP cap ~20 members).
enum GroupLimits {
    static let maxMembers = 20
}
