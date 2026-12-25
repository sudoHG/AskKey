import AskKeyBroker
import CryptoKit
import GRDB
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Acts at the commits of one Mac's library: it refuses every one after the first `allowed`, as a stop there or a
/// storage that fails would, and calls `onCommit` with the number of each one made.
final class SyncCommitObserver: TransactionObserver, @unchecked Sendable {
    struct Refused: Error {}

    private let lock = NSLock()
    private var allowed: Int
    private var made = 0
    private let onCommit: @Sendable (Int) -> Void

    init(allowing allowed: Int = .max, onCommit: @escaping @Sendable (Int) -> Void = { _ in }) {
        (self.allowed, self.onCommit) = (allowed, onCommit)
    }

    var count: Int { lock.withLock { made } }
    /// From now on nothing commits.
    func refuseAll() { lock.withLock { allowed = 0 } }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseWillCommit() throws {
        try lock.withLock { if made >= allowed { throw Refused() } }
    }
    func databaseDidCommit(_ db: Database) {
        let count = lock.withLock {
            made += 1
            return made
        }
        onCommit(count)
    }
    func databaseDidRollback(_ db: Database) {}
}

extension SyncTestMac {
    /// An item ID that starts with `text`'s first letters, so a test can choose the order of two record names: `a…`
    /// comes before `b…`, and both before `z…`.
    nonisolated static func id(_ text: String) -> SyncID {
        SyncID(rawValue: Data("\(text)    ".utf8.prefix(4)) + Data(SHA256.hash(data: Data(text.utf8)).prefix(12)))!
    }

    nonisolated static func content(_ name: String, _ value: String = "synthetic-value", permission: CredentialPermission = .ask,
                                    deletedAt: Date? = nil) throws -> Data {
        let credential = BackupSnapshot.Credential(
            name: name, payloadKind: .text, components: [CredentialComponentInput(name: "VALUE", value: .text(value), delivery: .none)],
            usageInstructions: "", privateNotes: "", groupName: nil, permission: permission, expiresAt: nil,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000), updatedAt: Date(timeIntervalSince1970: 1_800_000_100), deletedAt: deletedAt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(CodedCredential(credential))
    }

    /// A version this Mac signs, with the counters each Mac holds in its vector. Nil content is a tombstone.
    func version(_ itemID: SyncID, _ counters: [(SyncTestMac, UInt64)], kind: SyncItemKind = .credential, origin: SyncID? = nil,
                 resolves: [SyncDigest] = [], content: Data?, contentFormat: UInt16? = nil, epoch: UInt32 = 1) throws -> SyncItemVersion {
        try SyncItemVersion.make(
            kind: kind, libraryID: Self.libraryID, itemID: itemID, originID: origin, writerAdmission: admission, firstEpoch: epoch,
            writtenAt: clock.now(), vector: SyncVersionVector(Dictionary(uniqueKeysWithValues: counters.map { ($0.identity.deviceID, $1) })),
            resolves: resolves.sorted(), contentFormat: contentFormat ?? (content == nil ? 0 : 1), content: content ?? Data(),
            identity: identity)
    }

    /// The version as the record that holds it, under `epoch`'s content key.
    func sealed(_ version: SyncItemVersion, epoch: UInt32 = 1) async throws -> SyncFetchedRecord {
        let keys = try await pass.keyring.epochKeys, key = try XCTUnwrap(keys[epoch])
        let body = try version.sealed(contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Self.libraryID, epoch: epoch), wrapEpoch: epoch)
        return SyncFetchedRecord(type: .item, name: SyncRecordName.item(version.itemID).text, formatVersion: 1, epoch: Int64(epoch),
                                 body: body, systemFields: Data())
    }

    /// A credential version of this Mac's, sealed.
    func item(_ itemID: SyncID, _ counters: [(SyncTestMac, UInt64)], _ name: String, _ value: String = "synthetic-value",
              permission: CredentialPermission = .ask, epoch: UInt32 = 1) async throws -> SyncFetchedRecord {
        try await sealed(try version(itemID, counters, content: Self.content(name, value, permission: permission), epoch: epoch), epoch: epoch)
    }

    /// What a send builds with, with the coordinator's own counters.
    var buildContext: SyncBuildContext {
        get async throws {
            let pass = try await pass, counters = await coordinator.counters
            return SyncBuildContext(
                permit: SyncPermit(try vault.deviceAccess.permit(), libraryID: Self.libraryID, userRecordName: Self.account),
                libraryID: Self.libraryID, writerAdmission: try admission, epoch: pass.chain.state.newestEpoch, identity: identity,
                frozen: false, nextCounter: counters.next)
        }
    }

    // MARK: What the library holds

    func write(_ sql: String, _ arguments: StatementArguments = []) throws {
        try vault.store.db.write { try $0.execute(sql: sql, arguments: arguments) }
    }

    /// Makes every write of the item's row fail until `repair`. The row still opens; `damage` is what ends that.
    func fail(_ itemID: SyncID) throws {
        for event in ["INSERT", "UPDATE"] {
            try write("""
                CREATE TRIGGER "synthetic \(event) \(itemID.text)" BEFORE \(event) ON "sync_records"
                WHEN NEW."item_id" = x'\(itemID.rawValue.map { String(format: "%02x", $0) }.joined())'
                BEGIN SELECT RAISE(ABORT, 'synthetic'); END
                """)
        }
    }

    func repair(_ itemID: SyncID) throws {
        for event in ["INSERT", "UPDATE"] { try write(#"DROP TRIGGER "synthetic \#(event) \#(itemID.text)""#) }
    }

    /// Damages the item's own row on disk, so that it no longer opens. Returns what `restore` puts back.
    func damage(_ itemID: SyncID) throws -> Data {
        let sealed = try vault.store.db.read {
            try Data.fetchOne($0, sql: #"SELECT "sealed" FROM "sync_records" WHERE "item_id" = ?"#, arguments: [itemID.rawValue])
        }
        try restore(itemID, Data([0]))
        return try XCTUnwrap(sealed)
    }

    func restore(_ itemID: SyncID, _ sealed: Data) throws {
        try write(#"UPDATE "sync_records" SET "sealed" = ? WHERE "item_id" = ?"#, [sealed, itemID.rawValue])
    }

    func observe(_ observer: SyncCommitObserver) throws { try vault.store.db.add(transactionObserver: observer, extent: .databaseLifetime) }
    func stopObserving(_ observer: SyncCommitObserver) throws { try vault.store.db.remove(transactionObserver: observer) }

    /// How many commits a refresh with nothing to fetch makes before its heads and items: those of the fetch and the
    /// chain. The last one of an applied fetch is its date.
    func commitsBeforeItems() async throws -> Int {
        let counting = SyncCommitObserver()
        try observe(counting)
        try await coordinator.refresh()
        try stopObserving(counting)
        return counting.count - 1
    }

    /// The names of the staged item rows, and of the staged heads, in fetch order.
    var stagedItems: [String] { get throws { try staged("i") } }
    var stagedHeads: [String] { get throws { try staged("h") } }

    private func staged(_ prefix: String) throws -> [String] {
        try vault.store.db.read {
            try String.fetchAll($0, sql: #"SELECT "record_name" FROM "sync_inbound" WHERE "record_name" LIKE ? ORDER BY "sequence""#,
                                arguments: [prefix + "%"])
        }
    }

    /// The last head of the member with this admission that is kept here.
    func keptHead(_ admission: SyncDigest) throws -> SyncHead? { try vault.syncHeads(of: [admission]).first }

    /// The names of the records set aside.
    var setAside: [String] { get throws { try vault.syncSetAsideRecords().map(\.recordName) } }

    /// Damages the row of a member's head on disk, so that it no longer opens.
    func damageHead(_ admission: SyncDigest) throws {
        try write(#"UPDATE "sync_heads" SET "sealed" = x'00' WHERE "member" = ?"#, [admission.rawValue])
    }

    func credentialID(_ itemID: SyncID) throws -> String? {
        try vault.store.readSyncTables { try $0.itemRecord(itemID)?.credentialID }
    }

    /// Each credential as `name = value`, by name, `(deleted)` in the Recycle Bin.
    var credentials: [String] {
        get throws {
            let store = try vault.store
            let rows = try store.db.read { try CredentialRecord.fetchAll($0) }
            return try rows.map { row in
                let snapshot = try row.snapshotCredential(key: store.requireCredentialAuthenticationKey(), validating: false)
                let value = if case .text(let text)? = snapshot.components.first?.value { text } else { "" }
                return "\(snapshot.name) = \(value), \(snapshot.permission)" + (row.deletedAt == nil ? "" : " (deleted)")
            }.sorted()
        }
    }

    /// Edits a credential here, as the person would.
    func edit(_ itemID: SyncID, _ name: String, _ value: String) throws {
        let id = try XCTUnwrap(credentialID(itemID))
        let tag = try XCTUnwrap(vault.store.credentialRowTag(id: id))
        _ = try vault.updateTextCredential(id: id, expectedTag: tag, .init(name: name, value: value), using: .accepted)
    }

    /// What a pass leaves, without what is random in it. A stop may add a collision to the events: a version that is
    /// staged twice can be held for a moment, until its second copy applies.
    var state: [String] {
        get async throws {
            let position = try await pass.chain.state.position, applied = await coordinator.isApplied
            var state = ["position \(position)", "applied \(applied)"]
            state += try credentials.map { "credential " + $0 }
            state += try vault.syncHolds().map { "hold \($0.itemID) withdrawn \($0.isWithdrawn)" }.sorted()
            state += try vault.syncConflicts().map { "conflict \($0.itemID) \($0.kind) ready \($0.isReady)" }.sorted()
            state += try vault.syncCollisions().map { "collision \($0.itemID)" }.sorted()
            state += try vault.syncSetAsideRecords().map { "set aside " + $0.recordName }
            state += try vault.syncCredentialsToChange().flatMap(\.entries).map { "exposed " + $0.name }.sorted()
            state += try vault.syncPendingIntents().map { "intent \($0.action)" }
            state += try vault.syncBuiltVersions().map { "built \(try $0.version().kind)" }
            state += try vault.syncApplyFailures().map { "failing \($0.key) \($0.value)" }.sorted()
            return try state + stagedItems.map { "staged " + $0 }
        }
    }
}
