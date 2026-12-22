import Foundation
import GRDB

/// A sync table that cannot be used: the library is not at `askkey-0004-sync`,
/// or a row did not open under the local table key (credential-sync spec → Local storage).
package enum SyncStorageError: Error, Equatable, Sendable {
    /// The schema is not current, so nothing reads or writes a sync table.
    case unavailable
    /// A row failed to open, or one of its columns had another storage type.
    case rowRefused(table: String)
    /// A sync Keychain value failed its authentication or format check.
    case keychainValueRefused
    /// A writer mark below the stored one for the same device.
    case writerMarkRegression
    /// The library binding this work began under has ended: by a Leave, a removal or an identity reset.
    case bindingEnded
}

/// What a store has confirmed about `askkey-0004-sync`. Only `.beforeSync`, which a
/// successful schema read established, allows the pre-0004 behavior; an unconfirmed
/// state is settled inside each transaction that needs it, so a transient read error
/// never makes a current library look older or lose access.
enum SyncSchemaState: Equatable, Sendable {
    case current, beforeSync, unconfirmed
}

/// The twelve sync tables of `askkey-0004-sync`, with their plaintext columns
/// in declared order. Every other column is `sealed`.
package enum SyncTable: String, CaseIterable, Sendable {
    case state = "sync_state"
    case records = "sync_records"
    case inbound = "sync_inbound"
    case held = "sync_held"
    case outbound = "sync_outbound"
    case chain = "sync_chain"
    case envelopes = "sync_envelopes"
    case heads = "sync_heads"
    case recycle = "sync_recycle"
    case events = "sync_events"
    case exposures = "sync_exposures"
    case setAside = "sync_set_aside"

    package enum ColumnType: Sendable { case text, integer, blob }

    package struct Column: Sendable {
        package let name: String
        package let type: ColumnType
        package let nullable: Bool
    }

    package var columns: [Column] {
        func column(_ name: String, _ type: ColumnType, nullable: Bool = false) -> Column {
            Column(name: name, type: type, nullable: nullable)
        }
        switch self {
        case .state: return [column("key", .text)]
        case .records: return [column("item_id", .blob), column("kind", .integer),
                               column("credential_id", .text, nullable: true)]
        case .inbound, .outbound: return [column("sequence", .integer), column("record_name", .text)]
        case .held: return [column("item_id", .blob), column("digest", .blob), column("reason", .integer)]
        case .chain: return [column("digest", .blob), column("position", .integer), column("predecessor", .blob)]
        case .envelopes: return [column("envelope_digest", .blob)]
        case .heads: return [column("member", .blob)]
        case .recycle: return [column("credential_id", .text), column("recycled_at", .text)]
        case .events: return [column("sequence", .integer)]
        case .exposures: return [column("entry_id", .blob)]
        case .setAside: return [column("record_name", .text)]
        }
    }

    /// The primary key's columns, a prefix of `columns`.
    package var keyColumnCount: Int { self == .held ? 2 : 1 }

    /// `AUTOINCREMENT` tables: the writer inserts the current maximum plus one
    /// inside its transaction, so the row's AAD can include its sequence.
    package var isSequenced: Bool { [.inbound, .outbound, .events].contains(self) }
}

enum SyncStorageSchema {
    /// The 0004 statements as the specification gives them. No backfill.
    static let createTablesSQL = """
    CREATE TABLE "sync_state"     ("key" TEXT PRIMARY KEY, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_records"   ("item_id" BLOB PRIMARY KEY, "kind" INTEGER NOT NULL, "credential_id" TEXT UNIQUE, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_inbound"   ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "record_name" TEXT NOT NULL, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_held"      ("item_id" BLOB NOT NULL, "digest" BLOB NOT NULL, "reason" INTEGER NOT NULL, "sealed" BLOB NOT NULL, PRIMARY KEY ("item_id", "digest"));
    CREATE TABLE "sync_outbound"  ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "record_name" TEXT NOT NULL, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_chain"     ("digest" BLOB PRIMARY KEY, "position" INTEGER NOT NULL, "predecessor" BLOB NOT NULL, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_envelopes" ("envelope_digest" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_heads"     ("member" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_recycle"   ("credential_id" TEXT PRIMARY KEY, "recycled_at" TEXT NOT NULL, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_events"    ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_exposures" ("entry_id" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
    CREATE TABLE "sync_set_aside" ("record_name" TEXT PRIMARY KEY, "sealed" BLOB NOT NULL);
    CREATE INDEX "sync_inbound_record_name" ON "sync_inbound"("record_name");
    CREATE INDEX "sync_outbound_record_name" ON "sync_outbound"("record_name");
    """
}

extension VaultStore {
    /// Runs `askkey-0004-sync` once 0003 is complete, as its own transaction,
    /// at most once per opening: adoption repeats the preparation and keeps
    /// this outcome. Any failure rolls the migration back and leaves the
    /// library at 0003: it opens, writes and purges as before with agent
    /// access unpaused, and only sync is unavailable until a later opening.
    func prepareSyncStorage() {
        guard !syncStoragePrepared else { return }
        syncStoragePrepared = true
        do {
            if try db.read(CurrentLibrarySchema.opening) == .componentMetadata {
                try CurrentLibrarySchema.migrator().migrate(db, upTo: CurrentLibrarySchema.syncIdentifier)
            }
        } catch {
            NSLog("Ask Key could not add the sync tables: \(type(of: error)).")
        }
        // A confirmed current schema is final; anything else is what a read shows now.
        guard syncSchema != .current else { return }
        switch try? db.read(CurrentLibrarySchema.opening) {
        case .current?: syncSchema = .current
        case .componentMetadata?: syncSchema = .beforeSync
        default: syncSchema = .unconfirmed
        }
    }

    /// Whether this transaction may use the sync tables. An unconfirmed state
    /// is settled by verifying the schema inside the transaction.
    func syncTablesExist(_ db: Database) throws -> Bool {
        switch syncSchema {
        case .current: return true
        case .beforeSync: return false
        case .unconfirmed:
            switch try CurrentLibrarySchema.opening(db) {
            case .current: return true
            case .componentMetadata: return false
            default: throw VaultBootstrapError.invalidState
            }
        }
    }
}
