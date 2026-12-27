import MeshCore
import Combine
import Foundation
import GRDB
import OSLog

/// Observable store over contacts, conversations and messages (PLAN §9).
/// Persistence only — crypto and transport live in MessageService.
@MainActor
final class ChatStore: ObservableObject {
    let database: AppDatabase

    @Published private(set) var contacts: [Contact] = []
    @Published private(set) var conversations: [Conversation] = []
    /// conversation id -> messages (sorted by ts then seq).
    @Published private(set) var messagesByConv: [String: [Message]] = [:]
    @Published private(set) var blocked: [Contact] = []
    /// message id -> reactions on it (PLAN-v5 §6.3 rich messages).
    @Published private(set) var reactionsByMessage: [String: [Reaction]] = [:]
    /// Messages from senders who are not contacts, awaiting a decision.
    @Published private(set) var pendingRequests: [MessageRequest] = []
    /// Local call log rows (`.callLog`) across every conversation, newest
    /// first — drives the Calls tab.
    @Published private(set) var callHistory: [Message] = []

    private var cancellables = Set<AnyCancellable>()
    private var observedConvs = Set<String>()

    init(database: AppDatabase) {
        self.database = database
        observeAll()
        observeExtras()
    }

    private func observeAll() {
        let reader = database.dbWriter

        ValueObservation.trackingConstantRegion { db -> ([Contact], [Conversation]) in
            let contacts = try Contact.order { $0.addedAt.desc }.fetchAll(db)
            let convs = try Conversation.order { $0.lastMessageAt.desc }.fetchAll(db)
            return (contacts, convs)
        }
        .publisher(in: reader, scheduling: .immediate)
        .sink(
            receiveCompletion: { _ in },
            receiveValue: { [weak self] contacts, conversations in
                self?.contacts = contacts.filter { !$0.isBlocked }
                self?.blocked = contacts.filter { $0.isBlocked }
                // Hidden rows hold pairwise ratchet state for group-only
                // members — never show them in the chat list.
                self?.conversations = conversations.filter { !$0.isHidden }
                for conv in conversations where self?.observedConvs.contains(conv.id) != true {
                    self?.observeMessages(conv: conv.id)
                }
            }
        )
        .store(in: &cancellables)
    }

    /// Reactions and requests are small tables — one observation each, for
    /// every conversation, rather than one per thread.
    private func observeExtras() {
        let reader = database.dbWriter
        ValueObservation.trackingConstantRegion { db -> [Reaction] in
            try Reaction.order { $0.ts.asc }.fetchAll(db)
        }
        .publisher(in: reader, scheduling: .immediate)
        .sink(
            receiveCompletion: { _ in },
            receiveValue: { [weak self] reactions in
                var grouped: [String: [Reaction]] = [:]
                for reaction in reactions {
                    grouped[reaction.messageID, default: []].append(reaction)
                }
                self?.reactionsByMessage = grouped
            }
        )
        .store(in: &cancellables)

        ValueObservation.trackingConstantRegion { db -> [MessageRequest] in
            try MessageRequest.order { $0.ts.asc }.fetchAll(db)
        }
        .publisher(in: reader, scheduling: .immediate)
        .sink(
            receiveCompletion: { _ in },
            receiveValue: { [weak self] requests in
                self?.pendingRequests = requests
            }
        )
        .store(in: &cancellables)

        // The Calls tab: every local call-log row, newest first.
        ValueObservation.trackingConstantRegion { db -> [Message] in
            try Message.fetchAll(
                db,
                sql: "SELECT * FROM message WHERE kind = ? ORDER BY ts DESC, id DESC",
                arguments: [Message.Kind.callLog.rawValue]
            )
        }
        .publisher(in: reader, scheduling: .immediate)
        .sink(
            receiveCompletion: { _ in },
            receiveValue: { [weak self] calls in
                self?.callHistory = calls
            }
        )
        .store(in: &cancellables)
    }

    private func observeMessages(conv: String) {
        observedConvs.insert(conv)
        let reader = database.dbWriter
        ValueObservation.trackingConstantRegion { db -> [Message] in
            try Message.filter { $0.conv == conv }
                .order { [$0.ts.asc, $0.seq.asc] }
                .fetchAll(db)
        }
        .publisher(in: reader, scheduling: .immediate)
        .sink(
            receiveCompletion: { _ in },
            receiveValue: { [weak self] messages in
                self?.messagesByConv[conv] = messages
            }
        )
        .store(in: &cancellables)
    }

    // MARK: Settings

    func setting(_ key: String) -> String? {
        try? database.dbWriter.read { db in
            try Setting.fetchOne(db, key: key)?.value
        }
    }

    func setSetting(_ key: String, _ value: String?) {
        _ = try? database.dbWriter.write { db in
            if let value {
                var setting = Setting(key: key, value: value)
                try setting.save(db)
            } else if var existing = try Setting.filter { $0.key == key }.fetchOne(db) {
                try existing.delete(db)
            }
        }
    }

    // MARK: Contacts

    @discardableResult
    func addContact(from card: ContactCard) -> Contact? {
        guard let identity = card.identity, let fp = identity.fingerprint else { return nil }
        let routingID = fp.hexString
        let endpointsData = (try? JSONEncoder().encode(card.endpoints)) ?? Data()
        let relayList = card.allRelays
        let relaysData = (try? JSONEncoder().encode(relayList)) ?? Data()
        let relayURLsJSON = String(data: relaysData, encoding: .utf8) ?? "[]"

        let contact = Contact(
            routingID: routingID,
            bundle: identity.base64,
            alias: card.alias,
            relayURL: card.relay ?? relayList.first,
            endpointsJSON: String(data: endpointsData, encoding: .utf8) ?? "[]",
            tailscaleInvite: card.tailscaleInvite,
            isBlocked: false,
            addedAt: Date().timeIntervalSince1970,
            capsJSON: PeerCapabilities(card.caps ?? []).json,
            bio: Self.normalizedBio(card.bio),
            relayURLsJSON: relayURLsJSON
        )

        _ = try? database.dbWriter.write { db in
            if var existing = try Contact.fetchOne(db, key: routingID) {
                // Re-adding refreshes the card's hints (relay, endpoints,
                // capabilities) but keeps what only this device knows.
                existing.bundle = identity.base64
                existing.relayURL = card.relay ?? relayList.first
                existing.relayURLsJSON = relayURLsJSON
                existing.endpointsJSON = contact.endpointsJSON
                existing.capsJSON = contact.capsJSON
                if !card.alias.isEmpty { existing.alias = card.alias }
                if let bio = Self.normalizedBio(card.bio) { existing.bio = bio }
                try existing.save(db)
                return
            }
            var savedContact = contact
            try savedContact.save(db)
            if try Conversation.filter { $0.peerRoutingID == routingID }.fetchOne(db) == nil {
                var conversation = Conversation(
                    id: UUID().uuidString,
                    peerRoutingID: routingID,
                    title: card.alias,
                    isGroup: false,
                    lastMessageAt: 0,
                    unreadCount: 0,
                    recvSeqWatermark: 0,
                    sendSeq: 0,
                    sendChain: nil,
                    recvChain: nil,
                    createdAt: Date().timeIntervalSince1970
                )
                try conversation.save(db)
            }
        }
        return contact
    }

    func contact(routingID: String) -> Contact? {
        try? database.dbWriter.read { db in
            try Contact.fetchOne(db, key: routingID)
        }
    }

    func conversation(peerRoutingID: String) -> Conversation? {
        try? database.dbWriter.read { db in
            try Conversation.filter { $0.peerRoutingID == peerRoutingID }.fetchOne(db)
        }
    }

    func conversation(id: String) -> Conversation? {
        try? database.dbWriter.read { db in
            try Conversation.fetchOne(db, key: id)
        }
    }

    func updateEndpoints(routingID: String, endpoints: [Endpoint], replace: Bool) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
            if replace {
                contact.endpoints = endpoints
            } else {
                var merged = contact.endpoints
                for e in endpoints where !merged.contains(e) { merged.append(e) }
                contact.endpoints = merged
            }
            try contact.save(db)
        }
    }

    func recordLastGood(routingID: String, endpoint: Endpoint) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
            contact.lastGoodKind = endpoint.kind.rawValue
            contact.lastGoodHost = endpoint.host
            contact.lastGoodPort = endpoint.port
            try contact.save(db)
        }
    }

    func setBlocked(routingID: String, blocked: Bool) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
            contact.isBlocked = blocked
            try contact.save(db)
        }
    }

    /// Contact rename — local only, never sent to the peer.
    func renameContact(routingID: String, to name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
            contact.customAlias = (trimmed?.isEmpty ?? true) ? nil : trimmed
            try contact.save(db)
            // The list title follows the contact for 1:1 threads.
            if var conv = try Conversation.filter { $0.peerRoutingID == routingID }.fetchOne(db), !conv.isGroup {
                conv.title = contact.displayName
                try conv.save(db)
            }
        }
    }

    /// Apply a peer's shared profile (card or `profile` control payload).
    /// A local `customAlias` rename always wins for display; `alias` is the
    /// identity's own current name. `nil` fields leave that field unchanged;
    /// an empty bio clears it.
    func updateProfile(routingID: String, alias: String?, bio: String?) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
            if let alias {
                let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed.count <= 64 {
                    contact.alias = trimmed
                    if contact.customAlias == nil,
                       var conv = try Conversation.filter { $0.peerRoutingID == routingID }.fetchOne(db) {
                        conv.title = trimmed
                        try conv.save(db)
                    }
                }
            }
            if let bio {
                contact.bio = Self.normalizedBio(bio)
            }
            try contact.save(db)
        }
    }

    private static func normalizedBio(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(140))
    }

    /// The user compared safety numbers with the contact in person.
    func markVerified(routingID: String, at date: Date = Date()) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
            contact.verifiedAt = date.timeIntervalSince1970
            try contact.save(db)
        }
    }

    /// A capability the peer demonstrated on the wire (a bound body proves
    /// `aadBody` even when the card predates `caps`).
    func addCapability(_ capability: String, to routingID: String) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: routingID), !contact.capabilities.supports(capability) else { return }
            contact.capabilities.insert(capability)
            try contact.save(db)
        }
    }

    /// Drop queued mail from blocked senders and their request rows.
    func purgeRequests(from routingID: String) {
        _ = try? database.dbWriter.write { db in
            _ = try MessageRequest.filter { $0.senderRoutingID == routingID }.deleteAll(db)
        }
    }

    // MARK: Message requests (senders who are not contacts yet)

    /// Keep a decryptable message from a stranger until the user decides.
    func stageRequest(_ request: MessageRequest) {
        _ = try? database.dbWriter.write { db in
            var saved = request
            try saved.save(db)
        }
    }

    func messageRequests(from routingID: String? = nil) -> [MessageRequest] {
        (try? database.dbWriter.read { db in
            let all = try MessageRequest.order { $0.ts.asc }.fetchAll(db)
            guard let routingID else { return all }
            return all.filter { $0.senderRoutingID == routingID }
        }) ?? []
    }

    func deleteRequest(id: String) {
        _ = try? database.dbWriter.write { db in
            _ = try MessageRequest.filter { $0.id == id }.deleteAll(db)
        }
    }

    func deleteContact(routingID: String) {
        _ = try? database.dbWriter.write { db in
            let contact = try Contact.fetchOne(db, key: routingID)
            let deviceIDs = contact?.linkedDevices.map(\.routingID) ?? []
            _ = try Contact.filter { $0.routingID == routingID }.deleteAll(db)
            _ = try MessageRequest.filter { $0.senderRoutingID == routingID }.deleteAll(db)
            let convs = try Conversation.filter { $0.peerRoutingID == routingID }.fetchAll(db)
            for conv in convs {
                _ = try Message.filter { $0.conv == conv.id }.deleteAll(db)
                _ = try OutboxItem.filter { $0.conv == conv.id }.deleteAll(db)
                _ = try GapChain.filter { $0.conv == conv.id }.deleteAll(db)
                try conv.delete(db)
            }
            // Hidden ratchet rows for the contact's linked devices (no visible
            // conversation of their own).
            if !deviceIDs.isEmpty {
                _ = try Conversation.filter { $0.isHidden == true && deviceIDs.contains($0.peerRoutingID) }.deleteAll(db)
            }
        }
    }

    // MARK: Conversations

    /// Reserve the next send sequence; returns the *previous* send chain (nil =
    /// first message in this direction — caller derives the root from the session).
    func reserveOutgoing(convID: String) -> (seq: Int, previousChain: Data?)? {
        try? database.dbWriter.write { db -> (Int, Data?)? in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return nil }
            let previous = conv.sendChain.flatMap { Data(base64Encoded: $0) }
            let seq = conv.sendSeq + 1
            conv.sendSeq = seq
            try conv.save(db)
            return (seq, previous)
        }
    }

    /// Roll a reservation back (seal failed) — hand back the previous chain.
    func releaseOutgoing(convID: String, previousChain: Data?) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.sendSeq = max(0, conv.sendSeq - 1)
            conv.sendChain = previousChain?.base64EncodedString()
            try conv.save(db)
        }
    }

    /// Commit an outgoing message after sealing.
    func commitOutgoing(convID: String, message: Message, seq: Int, nextChain: String) {
        commitOutgoing(convID: convID, message: message, seq: seq, nextChain: nextChain, replacingPlaceholder: nil)
    }

    /// Commit an outgoing message, optionally replacing a placeholder row that
    /// was shown optimistically while the attachment uploaded (single write —
    /// observers see placeholder → real swap atomically, no flicker).
    /// `envelopeData` (sealed wire bytes) rides in the SAME transaction so the
    /// outbox retry can resend identical bytes (PLAN-v5 §6.2).
    func commitOutgoing(convID: String, message: Message, seq: Int, nextChain: String, replacingPlaceholder placeholderID: String?, envelopeData: Data? = nil) {
        do {
            try database.dbWriter.write { db in
                guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
                conv.sendSeq = max(conv.sendSeq, seq)
                conv.sendChain = nextChain
                conv.lastMessageAt = message.ts / 1000
                try conv.save(db)
                var savedMessage = message
                try savedMessage.save(db)
                var outbox = OutboxItem(
                    messageID: message.id,
                    conv: convID,
                    attempts: 0,
                    nextRetryAt: 0,
                    lastError: nil,
                    envelopeData: envelopeData
                )
                try outbox.save(db)
                if let placeholderID {
                    _ = try Message.filter { $0.id == placeholderID }.deleteAll(db)
                }
            }
        } catch {
            // A silently failed commit loses the message — never keep it quiet.
            Logger(subsystem: "app.meshage", category: "store")
                .error("commit failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Queue a control envelope (reaction, edit, delete, timer change) that
    /// has no bubble of its own. It still owns a seq and a ratchet step, so it
    /// rides the same outbox and retry path as a message.
    func commitOutgoingControl(messageID: String, convID: String, seq: Int, nextChain: String, envelopeData: Data) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.sendSeq = max(conv.sendSeq, seq)
            conv.sendChain = nextChain
            try conv.save(db)
            var item = OutboxItem(
                messageID: messageID, conv: convID, attempts: 0, nextRetryAt: 0,
                lastError: nil, envelopeData: envelopeData
            )
            try item.save(db)
        }
    }

    /// Optimistic outgoing attachment row — visible the instant the user picks
    /// media, before the blob upload finishes (M5 UX: "add" means it shows up).
    func commitAttachmentPlaceholder(convID: String, message: Message) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.lastMessageAt = message.ts / 1000
            try conv.save(db)
            var saved = message
            try saved.save(db)
        }
    }

    func updateOutbox(messageID: String, attempts: Int, nextRetryAt: Double, error: String?) {
        _ = try? database.dbWriter.write { db in
            guard var item = try OutboxItem.fetchOne(db, key: messageID) else { return }
            item.attempts = attempts
            item.nextRetryAt = nextRetryAt
            item.lastError = error
            try item.save(db)
        }
    }

    func clearOutbox(messageID: String) {
        _ = try? database.dbWriter.write { db in
            _ = try OutboxItem.filter { $0.messageID == messageID }.deleteAll(db)
        }
    }

    func pendingOutbox(now: Double = Date().timeIntervalSince1970) -> [OutboxItem] {
        (try? database.dbWriter.read { db in
            try OutboxItem.filter { $0.nextRetryAt <= now }.order { $0.nextRetryAt }.fetchAll(db)
        }) ?? []
    }

    // MARK: Messages

    /// The announcement row that carries `blobID`, if it has landed.
    func attachmentMessage(blobID: String) -> Message? {
        (try? database.dbWriter.read { db in
            try Message.filter(Column("attachmentJSON") != nil).fetchAll(db).first { $0.attachmentMeta?.blobID == blobID }
        }) ?? nil
    }

    /// All rows for one conversation, oldest first, read straight from the
    /// database (used as a fallback when the live observation hasn't emitted).
    func messages(in convID: String) -> [Message] {
        (try? database.dbWriter.read { db in
            try Message.filter { $0.conv == convID }
                .order { [$0.ts.asc, $0.seq.asc] }
                .fetchAll(db)
        }) ?? []
    }

    func message(id: String) -> Message? {
        try? database.dbWriter.read { db in
            try Message.fetchOne(db, key: id)
        }
    }

    func messageState(messageID: String) -> String? {
        try? database.dbWriter.read { db in
            try Message.fetchOne(db, key: messageID)?.state
        }
    }

    func markMessageState(messageID: String, state: MessageDeliveryState) {
        _ = try? database.dbWriter.write { db in
            guard var message = try Message.fetchOne(db, key: messageID) else { return }
            message.state = state.rawValue
            try message.save(db)
        }
    }

    /// Apply one receipt state to many messages at once. Receipts describe
    /// OUR outgoing messages only, and never move a `.read` back to
    /// `.delivered` (two receipts racing over different paths).
    func markMessageStates(messageIDs: [String], state: MessageDeliveryState) {
        guard !messageIDs.isEmpty else { return }
        _ = try? database.dbWriter.write { db in
            for id in messageIDs {
                if var message = try Message.fetchOne(db, key: id), message.direction == "out",
                   message.state != MessageDeliveryState.read.rawValue {
                    message.state = state.rawValue
                    try message.save(db)
                }
            }
        }
    }

    /// The contact behind a thread moved to a new identity (identity handoff,
    /// PLAN §2). Contacts are keyed by routing ID — which IS the fingerprint —
    /// so the row is replaced, the thread re-linked, and the pairwise ratchet
    /// restarted: the new device derives a different session and numbers its
    /// messages from 1 again. History stays.
    func applyIdentityHandoff(from oldRoutingID: String, to successor: IdentityPublicBundle) {
        guard let newRoutingID = successor.fingerprint?.hexString, newRoutingID != oldRoutingID else { return }
        _ = try? database.dbWriter.write { db in
            guard let old = try Contact.fetchOne(db, key: oldRoutingID) else { return }
            var moved = Contact(
                routingID: newRoutingID,
                bundle: successor.base64,
                alias: old.alias,
                relayURL: old.relayURL,
                endpointsJSON: "[]", // the new device publishes its own
                tailscaleInvite: old.tailscaleInvite,
                isBlocked: old.isBlocked,
                addedAt: old.addedAt,
                customAlias: old.customAlias,
                capsJSON: old.capsJSON,
                verifiedAt: 0 // a new key has not been verified in person
            )
            try old.delete(db)
            try moved.save(db)
            let convs = try Conversation.filter { $0.peerRoutingID == oldRoutingID }.fetchAll(db)
            for var conv in convs {
                conv.peerRoutingID = newRoutingID
                conv.recvSeqWatermark = 0
                conv.recvChain = nil
                conv.sendSeq = 0
                conv.sendChain = nil
                try conv.save(db)
                // Envelopes sealed for the old session can never be opened.
                _ = try OutboxItem.filter { $0.conv == conv.id }.deleteAll(db)
                _ = try GapChain.filter { $0.conv == conv.id }.deleteAll(db)
            }
        }
    }

    /// Flip every still-unread incoming message of the thread to `.read` and
    /// return their ids — exactly the set a (single, batched) read receipt
    /// covers, and never the same id twice.
    func markIncomingRead(convID: String) -> [String] {
        (try? database.dbWriter.write { db -> [String] in
            let unread = try Message
                .filter { $0.conv == convID && $0.direction == "in" && $0.state == MessageDeliveryState.delivered.rawValue }
                .fetchAll(db)
            for var message in unread {
                message.state = MessageDeliveryState.read.rawValue
                try message.save(db)
            }
            return unread.map(\.id)
        }) ?? []
    }

    /// A sequence position the peer sent but this device gave up decrypting:
    /// a local divider row, so the gap is visible instead of silent.
    func appendGap(convID: String, seq: Int, ts: Double) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            var gap = Message(
                id: "gap-\(convID)-\(seq)",
                conv: convID,
                senderRoutingID: conv.peerRoutingID,
                seq: seq,
                ts: ts,
                kind: .gap,
                text: nil,
                attachmentJSON: nil,
                callJSON: nil,
                direction: "in",
                state: "delivered",
                receivedAt: Date().timeIntervalSince1970
            )
            try gap.save(db)
        }
    }

    /// A local notice line (no wire form of its own).
    func appendSystem(convID: String, id: String, text: String, incoming: Bool, ts: Double) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.lastMessageAt = max(conv.lastMessageAt, ts / 1000)
            try conv.save(db)
            var notice = Message(
                id: id,
                conv: convID,
                senderRoutingID: "",
                seq: 0,
                ts: ts,
                kind: .system,
                text: text,
                attachmentJSON: nil,
                callJSON: nil,
                direction: incoming ? "in" : "out",
                state: "delivered",
                receivedAt: Date().timeIntervalSince1970
            )
            try notice.save(db)
        }
    }

    /// The sender replaced a message's text.
    func applyEdit(messageID: String, newText: String, editedAt: Double) {
        _ = try? database.dbWriter.write { db in
            guard var message = try Message.fetchOne(db, key: messageID), message.kind == .text else { return }
            message.text = newText
            message.editedAt = editedAt
            try message.save(db)
        }
    }

    /// The sender withdrew a message for everyone: a tombstone keeps the seq
    /// and the position in the thread, the content goes.
    func applyRemoteDelete(messageID: String, at date: Double) {
        _ = try? database.dbWriter.write { db in
            guard var message = try Message.fetchOne(db, key: messageID) else { return }
            guard message.deletedAt == nil else { return }
            message.deletedAt = date
            message.text = nil
            message.attachmentJSON = nil
            try message.save(db)
            _ = try Reaction.filter { $0.messageID == messageID }.deleteAll(db)
        }
    }

    /// Delete every message of a thread for this device only. The
    /// conversation row, its contact and — crucially — the ratchet state
    /// stay: a reset ratchet would make the peer's next messages look like
    /// replays and get dropped.
    func clearMessages(convID: String) {
        _ = try? database.dbWriter.write { db in
            _ = try Message.filter { $0.conv == convID }.deleteAll(db)
            _ = try Reaction.filter(sql: "messageID IN (SELECT id FROM message WHERE conv = ?)", arguments: [convID]).deleteAll(db)
            _ = try OutboxItem.filter { $0.conv == convID }.deleteAll(db)
            if var conv = try Conversation.fetchOne(db, key: convID) {
                conv.lastMessageAt = 0
                conv.unreadCount = 0
                try conv.save(db)
            }
        }
    }

    /// Delete for this device only (the peer's copy is untouched).
    func deleteMessageLocally(id: String) {
        _ = try? database.dbWriter.write { db in
            _ = try Message.filter { $0.id == id }.deleteAll(db)
            _ = try Reaction.filter { $0.messageID == id }.deleteAll(db)
            _ = try OutboxItem.filter { $0.messageID == id }.deleteAll(db)
        }
    }

    /// Remove one local call-log row and keep the conversation's ordering
    /// timestamp consistent with whatever message is now the latest.
    func deleteCallLog(id: String) {
        _ = try? database.dbWriter.write { db in
            guard let entry = try Message.fetchOne(db, key: id) else { return }
            try entry.delete(db)
            guard var conv = try Conversation.fetchOne(db, key: entry.conv) else { return }
            let latest = try Message.filter { $0.conv == entry.conv }
                .order(Column("ts").desc)
                .fetchOne(db)
            conv.lastMessageAt = latest.map { $0.ts / 1000 } ?? 0
            try conv.save(db)
        }
    }

    /// Remove every message whose disappearing timer ran out.
    @discardableResult
    func purgeExpired(now: Double = Date().timeIntervalSince1970) -> Int {
        (try? database.dbWriter.write { db -> Int in
            let expired = try Message.filter { $0.expiresAt != nil && $0.expiresAt <= now }.fetchAll(db)
            guard !expired.isEmpty else { return 0 }
            for message in expired {
                _ = try Reaction.filter { $0.messageID == message.id }.deleteAll(db)
                try message.delete(db)
            }
            return expired.count
        }) ?? 0
    }

    // MARK: Reactions

    func setReaction(messageID: String, senderRoutingID: String, emoji: String, ts: Double) {
        _ = try? database.dbWriter.write { db in
            guard try Message.fetchOne(db, key: messageID) != nil else { return }
            if emoji.isEmpty {
                _ = try Reaction
                    .filter { $0.messageID == messageID && $0.senderRoutingID == senderRoutingID }
                    .deleteAll(db)
            } else {
                var reaction = Reaction(messageID: messageID, senderRoutingID: senderRoutingID, emoji: emoji, ts: ts)
                try reaction.save(db)
            }
        }
    }

    // MARK: Gap stash (PLAN-v5 §6.3)

    /// Persist chain keys for skipped seqs so a relaunch still decrypts a late
    /// message inside the gap (the ratchet cannot run backward).
    func saveGapChains(convID: String, chains: [Int: Data]) {
        guard !chains.isEmpty else { return }
        _ = try? database.dbWriter.write { db in
            for (seq, chain) in chains {
                var row = GapChain(conv: convID, seq: seq, chain: chain)
                try row.save(db)
            }
        }
    }

    func loadGapChains(convID: String) -> [Int: Data] {
        var out: [Int: Data] = [:]
        guard let rows = try? database.dbWriter.read({ db in
            try GapChain.filter { $0.conv == convID }.fetchAll(db)
        }) else { return out }
        for row in rows { out[row.seq] = row.chain }
        return out
    }

    func removeGapChain(convID: String, seq: Int) {
        _ = try? database.dbWriter.write { db in
            _ = try GapChain.filter { $0.conv == convID && $0.seq == seq }.deleteAll(db)
        }
    }

    // MARK: Conversation preferences

    func setPinned(convID: String, pinned: Bool) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.isPinned = pinned
            try conv.save(db)
        }
    }

    /// Mute until `until` (Unix seconds); 0 unmutes.
    func setMuted(convID: String, until: Double) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.mutedUntil = until
            try conv.save(db)
        }
    }

    func setDraft(convID: String, draft: String?) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.draft = (draft?.isEmpty ?? true) ? nil : draft
            try conv.save(db)
        }
    }

    func setDisappearSeconds(convID: String, seconds: Int) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.disappearSeconds = max(0, seconds)
            try conv.save(db)
        }
    }

    /// Append one ended-call row to the conversation timeline (M6). Call rows
    /// are local-only — no outbox, no seq allocation, just the log + ordering.
    func appendCallLog(convID: String, message: Message) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.lastMessageAt = message.ts / 1000
            try conv.save(db)
            var saved = message
            try saved.save(db)
        }
    }

    func bumpUnread(convID: String, delta: Int) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.unreadCount = max(0, conv.unreadCount + delta)
            try conv.save(db)
        }
    }

    func markRead(convID: String) {
        _ = try? database.dbWriter.write { db in
            guard var conv = try Conversation.fetchOne(db, key: convID) else { return }
            conv.unreadCount = 0
            try conv.save(db)
        }
    }
}
