import MeshCore
import Combine
import Foundation
import GRDB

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

    private var cancellables = Set<AnyCancellable>()
    private var observedConvs = Set<String>()

    init(database: AppDatabase) {
        self.database = database
        observeAll()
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
                self?.conversations = conversations
                for conv in conversations where self?.observedConvs.contains(conv.id) != true {
                    self?.observeMessages(conv: conv.id)
                }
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

        let contact = Contact(
            routingID: routingID,
            bundle: identity.base64,
            alias: card.alias,
            relayURL: card.relay,
            endpointsJSON: String(data: endpointsData, encoding: .utf8) ?? "[]",
            tailscaleInvite: card.tailscaleInvite,
            isBlocked: false,
            addedAt: Date().timeIntervalSince1970
        )

        _ = try? database.dbWriter.write { db in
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

    func deleteContact(routingID: String) {
        _ = try? database.dbWriter.write { db in
            _ = try Contact.filter { $0.routingID == routingID }.deleteAll(db)
            let convs = try Conversation.filter { $0.peerRoutingID == routingID }.fetchAll(db)
            for conv in convs {
                _ = try Message.filter { $0.conv == conv.id }.deleteAll(db)
                _ = try OutboxItem.filter { $0.conv == conv.id }.deleteAll(db)
                try conv.delete(db)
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
            print("meshage-store: commit failed: \(error.localizedDescription)")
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

    func markMessageState(messageID: String, state: MessageDeliveryState) {
        _ = try? database.dbWriter.write { db in
            guard var message = try Message.fetchOne(db, key: messageID) else { return }
            message.state = state.rawValue
            try message.save(db)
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
