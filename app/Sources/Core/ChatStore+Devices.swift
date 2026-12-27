import MeshCore
import Foundation
import GRDB
import OSLog

/// Linked devices (multi-device): per-contact delegated device bundles, our
/// own account device registry, and contact sync for newly linked devices.
extension ChatStore {

    // MARK: Contact linked devices

    /// Add or refresh one delegated device on a contact. The delegation is
    /// verified before it is stored — a bad signature is ignored.
    @discardableResult
    func upsertLinkedDevice(_ device: LinkedDevice, forContact routingID: String) -> Bool {
        guard let delegation = device.delegation, delegation.verify(),
              delegation.primaryRoutingID == routingID,
              delegation.deviceRoutingID == device.routingID else { return false }
        do {
            try database.dbWriter.write { db in
                guard var contact = try Contact.fetchOne(db, key: routingID) else { return }
                var devices = contact.linkedDevices
                if let index = devices.firstIndex(where: { $0.routingID == device.routingID }) {
                    devices[index] = device
                } else {
                    devices.append(device)
                }
                contact.linkedDevices = devices
                try contact.save(db)
            }
            return true
        } catch {
            return false
        }
    }

    /// Remove a revoked device from a contact.
    func removeLinkedDevice(routingID deviceID: String, fromContact contactID: String) {
        _ = try? database.dbWriter.write { db in
            guard var contact = try Contact.fetchOne(db, key: contactID) else { return }
            var devices = contact.linkedDevices
            let before = devices.count
            devices.removeAll { $0.routingID == deviceID }
            guard devices.count != before else { return }
            contact.linkedDevices = devices
            try contact.save(db)
        }
    }

    /// The contact whose delegated device has routing ID `deviceRoutingID`.
    func contactOwningDevice(deviceRoutingID: String) -> Contact? {
        let contacts = (try? database.dbWriter.read { db in
            try Contact.filter(Column("devicesJSON") != "[]").fetchAll(db)
        }) ?? []
        for contact in contacts where contact.linkedDevices.contains(where: { $0.routingID == deviceRoutingID }) {
            return contact
        }
        return nil
    }

    /// Owner contact + matching device record for a device routing ID.
    func contactForDevice(deviceRoutingID: String) -> (contact: Contact, device: LinkedDevice)? {
        guard let contact = contactOwningDevice(deviceRoutingID: deviceRoutingID),
              let device = contact.linkedDevices.first(where: { $0.routingID == deviceRoutingID }) else { return nil }
        return (contact, device)
    }

    /// A Contact-shaped record for one of a contact's linked devices, used for
    /// pairwise sessions, routing and receipts addressed to that device.
    func deviceContact(deviceRoutingID: String) -> Contact? {
        guard let (owner, device) = contactForDevice(deviceRoutingID: deviceRoutingID) else { return nil }
        return Contact(
            routingID: device.routingID,
            bundle: device.bundle,
            alias: owner.displayName,
            relayURL: owner.relayURL,
            endpointsJSON: "[]",
            tailscaleInvite: nil,
            isBlocked: owner.isBlocked,
            addedAt: owner.addedAt,
            capsJSON: owner.capsJSON,
            relayURLsJSON: owner.relayURLsJSON
        )
    }

    /// A group member (across known groups) whose linked device has routing ID
    /// `deviceRoutingID`.
    func groupMemberOwningDevice(deviceRoutingID: String) -> (conversation: Conversation, member: GroupMember)? {
        let groups = (try? database.dbWriter.read { db in
            try Conversation.filter { $0.isGroup == true }.fetchAll(db)
        }) ?? []
        for group in groups {
            for member in group.groupMembers where member.deviceDelegations.contains(where: { $0.deviceRoutingID == deviceRoutingID }) {
                return (group, member)
            }
        }
        return nil
    }

    // MARK: Own account devices (settings)

    /// All devices of our own account (primary + linked), persisted in the
    /// `identity.devices` setting as JSON.
    func accountDevices() -> [AccountDevice] {
        guard let raw = setting("identity.devices"),
              let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([AccountDevice].self, from: data) else { return [] }
        return list
    }

    func setAccountDevices(_ devices: [AccountDevice]) {
        let data = (try? JSONEncoder().encode(devices)) ?? Data()
        setSetting("identity.devices", String(data: data, encoding: .utf8))
    }

    func addAccountDevice(_ device: AccountDevice) {
        var devices = accountDevices()
        if let index = devices.firstIndex(where: { $0.routingID == device.routingID }) {
            devices[index] = device
        } else {
            devices.append(device)
        }
        setAccountDevices(devices)
    }

    func removeAccountDevice(routingID: String) {
        var devices = accountDevices()
        devices.removeAll { $0.routingID == routingID }
        setAccountDevices(devices)
    }

    // MARK: Contact sync (primary → own linked devices / welcome)

    /// Snapshot of every contact in the form a linked device needs.
    func syncedContacts() -> [SyncedContact] {
        contacts.map { contact in
            SyncedContact(
                alias: contact.alias,
                bio: contact.bio,
                pub: contact.bundle,
                relay: contact.relayURL,
                relays: contact.relayURLs.isEmpty ? nil : contact.relayURLs,
                endpoints: contact.endpoints,
                caps: Array(contact.capabilities.values).sorted(),
                verifiedAt: contact.verifiedAt > 0 ? contact.verifiedAt : nil,
                customAlias: contact.customAlias,
                devices: contact.linkedDevices.isEmpty ? nil : contact.linkedDevices.map {
                    SyncedDevice(bundle: $0.bundle, label: $0.label, delegation: $0.delegation)
                }
            )
        }
    }

    /// Apply a contact list received from the primary (welcome) or from our
    /// own device (contact-sync). Upserts without touching local message data.
    func applySyncedContacts(_ synced: [SyncedContact]) {
        for contact in synced {
            upsertSyncedContact(contact)
        }
    }

    /// Upsert one synced contact (and its delegated devices).
    func upsertSyncedContact(_ synced: SyncedContact) {
        guard let identity = IdentityPublicBundle(base64: synced.pub),
              let fp = identity.fingerprint else { return }
        let routingID = fp.hexString
        let card = ContactCard(
            pub: synced.pub,
            alias: synced.alias,
            relay: synced.relay,
            endpoints: synced.endpoints,
            tailscaleInvite: nil,
            caps: synced.caps,
            bio: synced.bio,
            relays: synced.relays
        )
        let contact = addContact(from: card)
        guard contact != nil else { return }
        let devices: [LinkedDevice] = (synced.devices ?? []).compactMap { device in
            guard let bundle = device.identity, let deviceFP = bundle.fingerprint else { return nil }
            return LinkedDevice(
                routingID: deviceFP.hexString,
                bundle: device.bundle,
                label: device.label,
                delegation: device.delegation
            )
        }
        _ = try? database.dbWriter.write { db in
            guard var stored = try Contact.fetchOne(db, key: routingID) else { return }
            if let custom = synced.customAlias { stored.customAlias = custom }
            if let verified = synced.verifiedAt { stored.verifiedAt = verified }
            if let bio = synced.bio { stored.bio = bio }
            if !devices.isEmpty {
                var merged = stored.linkedDevices
                for device in devices {
                    if let delegation = device.delegation, !delegation.verify() { continue }
                    if let index = merged.firstIndex(where: { $0.routingID == device.routingID }) {
                        merged[index] = device
                    } else {
                        merged.append(device)
                    }
                }
                stored.linkedDevices = merged
            }
            try stored.save(db)
        }
    }

    // MARK: History backfill (newly linked device)

    /// Recent visible messages of one conversation in a form a newly linked
    /// device can import (newest `limit`, returned oldest first). Deleted rows
    /// and local-only notices are skipped.
    func historyForSync(convID: String, limit: Int = 200) -> [SyncedMessage] {
        let rows = (try? database.dbWriter.read { db -> [Message] in
            try Message.fetchAll(db, sql: """
                SELECT * FROM message
                WHERE conv = ? AND kind IN ('text', 'attachment') AND deletedAt IS NULL
                ORDER BY ts DESC, seq DESC
                LIMIT ?
                """, arguments: [convID, limit])
        }) ?? []
        return rows.reversed().map { message in
            SyncedMessage(
                id: message.id,
                sender: message.senderRoutingID,
                senderDevice: message.senderDeviceRoutingID,
                seq: message.seq,
                ts: message.ts,
                kind: message.kind.rawValue,
                text: message.text,
                attachmentJSON: message.attachmentJSON,
                direction: message.direction,
                state: message.state,
                replyTo: message.replyTo,
                editedAt: message.editedAt,
                deletedAt: message.deletedAt,
                expiresAt: message.expiresAt
            )
        }
    }

    /// Import a history batch into a conversation on a newly linked device.
    /// Existing rows (same canonical id) are left untouched. Returns the number
    /// of inserted rows.
    @discardableResult
    func importSyncedHistory(convID: String, messages: [SyncedMessage]) -> Int {
        guard !messages.isEmpty else { return 0 }
        var inserted = 0
        var maxTs: Double = 0
        _ = try? database.dbWriter.write { db in
            for item in messages {
                maxTs = max(maxTs, item.ts)
                guard try Message.fetchOne(db, key: item.id) == nil else { continue }
                let kind = Message.Kind(rawValue: item.kind) ?? .text
                var message = Message(
                    id: item.id,
                    conv: convID,
                    senderRoutingID: item.sender,
                    seq: item.seq,
                    ts: item.ts,
                    kind: kind,
                    text: item.text,
                    attachmentJSON: item.attachmentJSON,
                    callJSON: nil,
                    direction: item.direction,
                    state: item.state,
                    receivedAt: Date().timeIntervalSince1970,
                    replyTo: item.replyTo,
                    editedAt: item.editedAt,
                    deletedAt: item.deletedAt,
                    expiresAt: item.expiresAt,
                    wireID: nil,
                    senderDeviceRoutingID: item.senderDevice
                )
                try message.save(db)
                inserted += 1
            }
            if inserted > 0, var conv = try Conversation.fetchOne(db, key: convID) {
                conv.lastMessageAt = max(conv.lastMessageAt, maxTs / 1000)
                try conv.save(db)
            }
        }
        return inserted
    }

    // MARK: Unlink wipe

    /// Remove every local account row (contacts, conversations, messages,
    /// settings, outbox, cached attachments) when this device is unlinked or
    /// revoked. The identity keys are reset separately by IdentityManager.
    func wipeForUnlink() {
        _ = try? database.dbWriter.write { db in
            for table in ["contact", "conversation", "message", "reaction", "message_request",
                          "gap_chain", "outbox", "group_fanout", "setting"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: base.appendingPathComponent("attachments"))
    }

    // MARK: Receipts grouped by sending device (linked devices)

    /// Flip every unread incoming message of a 1:1 thread to `.read` and
    /// return `(sendingDeviceRoutingID, wireID)` pairs — the ids a read receipt
    /// must name on each sender device (linked devices each sent their own
    /// copy). Legacy single-device rows have `wireID == nil` → message id.
    func markIncomingReadByDevice(convID: String) -> [(deviceRoutingID: String, wireID: String)] {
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
}
