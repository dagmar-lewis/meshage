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

        return migrator
    }
}
