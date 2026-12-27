import Foundation
import GRDB

/// GRDB database + migrations (PLAN §9).
final class AppDatabase: Sendable {
    let dbWriter: any DatabaseWriter

    init(dbWriter: any DatabaseWriter) throws {
        self.dbWriter = dbWriter
        try migrator.migrate(dbWriter)
    }

    static func shared() throws -> AppDatabase {
        let url = appSupportURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path)
        return try AppDatabase(dbWriter: pool)
    }

    static func appSupportURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("meshage.sqlite")
    }

    static func inMemory() throws -> AppDatabase {
        try AppDatabase(dbWriter: DatabaseQueue())
    }

    var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "contact") { t in
                t.primaryKey("routingID", .text)
                t.column("bundle", .text).notNull()
                t.column("alias", .text).notNull()
                t.column("relayURL", .text)
                t.column("endpointsJSON", .text).notNull().defaults(to: "[]")
                t.column("lastGoodKind", .text)
                t.column("lastGoodHost", .text)
                t.column("lastGoodPort", .integer)
                t.column("tailscaleInvite", .text)
                t.column("isBlocked", .boolean).notNull().defaults(to: false)
                t.column("addedAt", .double).notNull()
            }

            try db.create(table: "conversation") { t in
                t.primaryKey("id", .text)
                t.column("peerRoutingID", .text).notNull().indexed()
                t.column("title", .text).notNull()
                t.column("isGroup", .boolean).notNull().defaults(to: false)
                t.column("lastMessageAt", .double).notNull().defaults(to: 0)
                t.column("unreadCount", .integer).notNull().defaults(to: 0)
                t.column("recvSeqWatermark", .integer).notNull().defaults(to: 0)
                t.column("sendSeq", .integer).notNull().defaults(to: 0)
                t.column("sendChain", .text)
                t.column("recvChain", .text)
                t.column("createdAt", .double).notNull()
            }

            try db.create(table: "message") { t in
                t.primaryKey("id", .text)
                t.column("conv", .text).notNull().indexed()
                t.column("senderRoutingID", .text).notNull()
                t.column("seq", .integer).notNull()
                t.column("ts", .double).notNull()
                t.column("kind", .text).notNull()
                t.column("text", .text)
                t.column("attachmentJSON", .text)
                t.column("direction", .text).notNull()
                t.column("state", .text).notNull()
                t.column("receivedAt", .double).notNull()
            }

            try db.create(table: "outbox") { t in
                t.primaryKey("messageID", .text)
                t.column("conv", .text).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("nextRetryAt", .double).notNull()
                t.column("lastError", .text)
            }

            try db.create(table: "setting") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }

        // M6: call-log rows carry a structured payload.
        migrator.registerMigration("v2") { db in
            try db.alter(table: "message") { t in
                t.add(column: "callJSON", .text)
            }
        }

        // v5 overhaul: the outbox stores the sealed wire envelope so a retry
        // resends identical bytes (same id/seq/ciphertext — idempotent on the
        // relay, PLAN-v5 §6.2).
        migrator.registerMigration("v3") { db in
            try db.alter(table: "outbox") { t in
                t.add(column: "envelopeData", .blob)
            }
        }

        // v4: what the PLAN-v5 delivery fixes and the rich-message features
        // persist — capability sets / renames / verification stamps on
        // contacts, pins / mutes / drafts / disappearing timer on
        // conversations, reply / edit / delete / expiry on messages, plus
        // message requests, reactions and the receive-side gap stash.
        migrator.registerMigration("v4") { db in
            try db.alter(table: "contact") { t in
                t.add(column: "customAlias", .text)
                t.add(column: "capsJSON", .text).notNull().defaults(to: "[]")
                t.add(column: "verifiedAt", .double).notNull().defaults(to: 0)
            }
            try db.alter(table: "conversation") { t in
                t.add(column: "isPinned", .boolean).notNull().defaults(to: false)
                t.add(column: "mutedUntil", .double).notNull().defaults(to: 0)
                t.add(column: "draft", .text)
                t.add(column: "disappearSeconds", .integer).notNull().defaults(to: 0)
            }
            try db.alter(table: "message") { t in
                t.add(column: "replyTo", .text)
                t.add(column: "editedAt", .double)
                t.add(column: "deletedAt", .double)
                t.add(column: "expiresAt", .double)
            }
            try db.create(table: "message_request") { t in
                t.primaryKey("id", .text)
                t.column("senderRoutingID", .text).notNull().indexed()
                t.column("senderBundle", .text).notNull()
                t.column("envelopeData", .blob).notNull()
                t.column("preview", .text).notNull().defaults(to: "")
                t.column("ts", .double).notNull()
            }
            try db.create(table: "reaction") { t in
                t.primaryKey(["messageID", "senderRoutingID"])
                t.column("messageID", .text).notNull().indexed()
                t.column("senderRoutingID", .text).notNull()
                t.column("emoji", .text).notNull()
                t.column("ts", .double).notNull()
            }
            try db.create(table: "gap_chain") { t in
                t.primaryKey(["conv", "seq"])
                t.column("conv", .text).notNull()
                t.column("seq", .integer).notNull()
                t.column("chain", .blob).notNull()
            }
        }

        // v5: profiles — optional short bio on contacts (from cards / profile
        // update payloads).
        migrator.registerMigration("v5") { db in
            try db.alter(table: "contact") { t in
                t.add(column: "bio", .text)
            }
        }

        // v6: fan-out groups (PLAN §6/M4) + relay failover lists.
        // - conversation gains the shared group id, applied revision and
        //   member list (bundles for sealing), plus `isHidden` for internal
        //   pairwise ratchet rows of group-only members.
        // - message gains `wireID`: the per-recipient envelope id of a group
        //   copy, while `id` stays the canonical group message id.
        // - group_fanout tracks every member copy of a group message/control
        //   payload (envelope id → parent message, member, delivery state).
        // - contact gains `relayURLsJSON` (primary + backup relay URLs).
        migrator.registerMigration("v6") { db in
            try db.alter(table: "contact") { t in
                t.add(column: "relayURLsJSON", .text).notNull().defaults(to: "[]")
            }
            try db.alter(table: "conversation") { t in
                t.add(column: "groupID", .text)
                t.add(column: "groupRevision", .integer).notNull().defaults(to: 0)
                t.add(column: "groupMembersJSON", .text).notNull().defaults(to: "[]")
                t.add(column: "isHidden", .boolean).notNull().defaults(to: false)
            }
            try db.alter(table: "message") { t in
                t.add(column: "wireID", .text)
            }
            try db.create(table: "group_fanout") { t in
                t.primaryKey("envelopeID", .text)
                t.column("messageID", .text).notNull().defaults(to: "")
                t.column("conv", .text).notNull().indexed()
                t.column("memberRoutingID", .text).notNull()
                t.column("state", .text).notNull()
                t.column("createdAt", .double).notNull()
            }
            try db.create(indexOn: "group_fanout", columns: ["messageID"])
            try db.create(indexOn: "conversation", columns: ["groupID"])
        }

        // v7: linked devices (multi-device).
        // - contact.devicesJSON: delegated device bundles authorized by the
        //   contact's primary identity (JSON array of LinkedDevice).
        // - message.senderDeviceRoutingID: the specific device that sent or
        //   received a copy, when it differs from the account routing id.
        migrator.registerMigration("v7") { db in
            try db.alter(table: "contact") { t in
                t.add(column: "devicesJSON", .text).notNull().defaults(to: "[]")
            }
            try db.alter(table: "message") { t in
                t.add(column: "senderDeviceRoutingID", .text)
            }
        }

        return migrator
    }
}
