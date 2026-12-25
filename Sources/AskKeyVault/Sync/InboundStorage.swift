import AskKeyDevices
import Foundation
import GRDB

/// A row of `sync_inbound` by its plaintext columns and size, read before the row itself, so that a pass
/// decides what fits in memory (credential-sync spec → Receiving).
package struct SyncStagedRow: Equatable, Sendable {
    package let sequence: Int64
    package let name: String
    package let byteCount: Int

    /// The most sealed bytes that one pass over the stage holds at once: 64 MiB.
    package static let budget = 64 << 20

    /// `rows` in their order, in batches that each hold at most `limit` bytes and always at least one row.
    package static func batches(_ rows: some Sequence<SyncStagedRow>, limit: Int) -> [[SyncStagedRow]] {
        var batches = [[SyncStagedRow]](), held = 0
        for row in rows {
            if batches.isEmpty || held + row.byteCount > limit {
                batches.append([])
                held = 0
            }
            batches[batches.count - 1].append(row)
            held += row.byteCount
        }
        return batches
    }
}

/// A row of `sync_inbound`. Without a record, the server reported a deletion.
package struct SyncStagedRecord: Sendable {
    package let sequence: Int64
    package let name: String
    package let record: SyncFetchedRecord?
}

/// What the receiver is done with after one batch of staged items, committed in one transaction once the batch's
/// applies have committed. The same settlement again changes nothing.
package struct SyncStageSettlement: Sendable {
    /// By record name, the sequence up to which its rows go.
    package var settled: [String: Int64] = [:]
    /// By record name.
    package var setAside: [String: SyncSetAsideRecord] = [:]
    /// Items whose record the server no longer has: the next save of each creates it. A send that is told the
    /// record is missing passes its item here too.
    package var missing: [SyncID] = []
    /// Rows that report a deletion. One stays, and is offered again, while an earlier copy of its record does:
    /// that copy, applied later, would store its own system fields again.
    package var deletions: [SyncStagedRow] = []
    /// By record name, how many passes in a row its apply has failed in; 0 ends the count.
    package var failures: [String: Int] = [:]
    /// The highest entry of this Mac in any vector the batch opened.
    package var ownCounter: UInt64 = 0

    package init() {}
}

/// The receiver's storage. As in `ChainStorage.swift`, each write is one short transaction that first checks its
/// binding and takes no exclusive change, so it may run under the gate lock.
extension Vault {
    /// Every staged row, by record name in ASCII order and then in fetch order.
    package func syncStagedRows(binding: Data) throws -> [SyncStagedRow] {
        try store.readSyncTables { tables in
            _ = try tables.liveBinding(binding)
            return try tables.stagedRows(orderedBy: #""record_name", "sequence""#)
        }
    }

    package func syncStagedRecord(_ row: SyncStagedRow, binding: Data) throws -> SyncStagedRecord {
        try store.readSyncTables { tables in
            _ = try tables.liveBinding(binding)
            return try tables.stagedRecord(row)
        }
    }

    /// Puts what the server holds by name in the place of staged rows that do not open, in one transaction, so that a stop
    /// never leaves neither. One that it does not have is staged as deleted, which a statement of the path is repaired for.
    package func replaceSyncStage(_ rows: [SyncStagedRow], with records: [SyncFetchedRecord], binding: Data) throws {
        try writeSync(binding) { tables, _ in
            for row in rows { try tables.delete(.inbound, where: ["sequence": row.sequence]) }
            for record in records { try tables.stage(record) }
            let there = Set(records.map(\.name))
            for name in Set(rows.map(\.name)).subtracting(there).sorted() { try tables.append(.inbound, [name], payload: Data()) }
        }
    }

    package func settleSyncStage(_ settlement: SyncStageSettlement, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            for (name, sequence) in settlement.settled { try tables.deleteStaged(name, through: sequence) }
            for record in settlement.setAside.values { try tables.mergeSetAside(record) }
            for itemID in settlement.missing { try tables.forgetServerRecord(itemID) }
            for row in settlement.deletions where try !tables.hasStaged(row.name, before: row.sequence) {
                try tables.deleteStaged(row.name, through: row.sequence)
            }
            if !settlement.failures.isEmpty {
                let failures = try tables.applyFailures().merging(settlement.failures) { $1 }.filter { $0.value > 0 }
                try tables.setState(.failing, PropertyListEncoder().encode(failures))
            }
            try tables.raiseCounters(seen: settlement.ownCounter)
        }
    }

    /// The records whose apply failed in the last pass over them, by name, with how many passes in a row it has.
    /// Nothing is sent or repaired over them (`syncSendsDue`).
    package func syncApplyFailures() throws -> [String: Int] {
        try store.readSyncTables { try $0.applyFailures() }
    }

    /// The items whose own row does not open, which every scan of a pass passes over.
    package func syncUnreadableRecords() throws -> [SyncUnreadableRecord] {
        try store.readSyncTables { try $0.scannedRecords().refused }
    }

    /// The items with a version held here whose row does not open.
    package func syncUnreadableHolds(reason: SyncHeldReason? = nil) throws -> [SyncID] {
        try store.readSyncTables { try $0.unreadableHolds(reason: reason) }
    }

    /// The departures on the chain up to the statement `tip` have been applied to what this Mac held
    /// (`SyncBindingPayload.departuresSettled`). With `leaving`, the state at the fork where a choice left the branch this
    /// Mac had followed, its own versions from there are queued again in the same transaction (`queueVersionsAgain`).
    package func saveSyncDeparturesSettled(_ tip: SyncDigest, leaving: SyncChainState? = nil, binding id: Data) throws {
        try writeSync(id) { tables, binding in
            var binding = binding
            if let leaving, let own = binding.admission.flatMap(SyncDigest.init(rawValue:)) {
                try tables.queueVersionsAgain(by: own, above: leaving.newestEpoch)
            }
            binding.departuresSettled = tip.rawValue
            try tables.setState(.binding, binding.encoded())
        }
    }

    // MARK: The counter's database copy

    package func syncCounters() throws -> SyncCounterPayload {
        try store.readSyncTables { try $0.counters() }
    }

    /// Reserved counters outlive the binding, as the Keychain mark does, so this checks none.
    package func saveSyncCounterMark(_ mark: UInt64) throws {
        try writeSyncTables { try $0.raiseCounters(mark: mark) }
    }

    /// A write outside a turn of the coordinator. It holds the gate's lock, as every write of a turn does, so that the library
    /// is not reopened over it.
    func writeSyncTables<T>(_ body: (SyncTables) throws -> T) throws -> T {
        try deviceState.withLock { try store.writeSyncTables(body) }
    }

    func writeSync(_ binding: Data, _ body: (SyncTables, SyncBindingPayload) throws -> Void) throws {
        try store.writeSyncTables { try body($0, try $0.liveBinding(binding)) }
    }
}

/// The `counter` row of `sync_state`. Neither number ever falls.
package struct SyncCounterPayload: Codable, Equatable, Sendable {
    /// The highest reserved counter, as the Keychain mark has it.
    package var mark: UInt64 = 0
    /// This Mac's highest entry in any fetched vector or head, kept because the row that carried it goes.
    package var seen: UInt64 = 0

    package init() {}
}

extension SyncTables {
    func stagedRows(orderedBy order: String) throws -> [SyncStagedRow] {
        try Row.fetchAll(db, sql: #"SELECT "sequence", "record_name", length("sealed") FROM "sync_inbound" ORDER BY \#(order)"#)
            .map { SyncStagedRow(sequence: $0[0], name: $0[1], byteCount: $0[2]) }
    }

    func stagedRecord(_ staged: SyncStagedRow) throws -> SyncStagedRecord {
        guard let row = try row(.inbound, where: ["sequence": staged.sequence]) else {
            throw SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue)
        }
        return SyncStagedRecord(sequence: staged.sequence, name: staged.name, record: row.payload.isEmpty ? nil
            : try SyncRawRecordPayload(row, in: .inbound).record(named: staged.name))
    }

    fileprivate func deleteStaged(_ name: String, through sequence: Int64) throws {
        try db.execute(sql: #"DELETE FROM "sync_inbound" WHERE "record_name" = ? AND "sequence" <= ?"#, arguments: [name, sequence])
    }

    /// Whether a record of the credential's item has arrived and is not processed, or is kept staged by rule.
    func hasStagedRecord(credentialID: String) throws -> Bool {
        guard let itemID = try boundRecord(credentialID: credentialID)?.itemID else { return false }
        return try hasStaged(SyncRecordName.item(itemID).text)
    }

    func hasStaged(_ name: String, before sequence: Int64 = .max) throws -> Bool {
        try Bool.fetchOne(db, sql: #"SELECT EXISTS (SELECT 1 FROM "sync_inbound" WHERE "record_name" = ? AND "sequence" < ?)"#,
                          arguments: [name, sequence]) == true
    }

    /// The server has no record of the item, so nor has it the one that was set aside. An item row that does not open keeps
    /// no usable system fields either.
    func forgetServerRecord(_ itemID: SyncID) throws {
        try deleteSetAside(SyncRecordName.item(itemID).text)
        // A held version that applies later would bring back the record that it came in.
        for var row in try heldRows(on: itemID) where row.arrival.version.systemFields != nil {
            row.arrival.version.systemFields = nil
            try saveHeld(row)
        }
        try noteUnrecorded(itemID, under: nil)
        do {
            guard var record = try itemRecord(itemID), record.payload.server != nil else { return }
            record.payload.server = nil
            try save(record)
        } catch SyncStorageError.rowRefused(table: SyncTable.records.rawValue) {}
    }

    func applyFailures() throws -> [String: Int] { try decodedState(.failing) ?? [:] }

    func counters() throws -> SyncCounterPayload { try decodedState(.counter) ?? SyncCounterPayload() }

    private func decodedState<T: Decodable>(_ key: SyncStateKey) throws -> T? {
        guard let stored = try state(key) else { return nil }
        guard let value = try? PropertyListDecoder().decode(T.self, from: stored) else {
            throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
        }
        return value
    }

    func raiseCounters(mark: UInt64 = 0, seen: UInt64 = 0) throws {
        guard max(mark, seen) > 0 else { return }
        let stored = try counters()
        var raised = stored
        raised.mark = max(stored.mark, mark)
        raised.seen = max(stored.seen, seen)
        if raised != stored { try setState(.counter, PropertyListEncoder().encode(raised)) }
    }
}
