import AskKeyDevices
import Foundation
import GRDB

/// A record as `sync_inbound` and `sync_chain` keep it: every field the server returned.
struct SyncRawRecordPayload: Codable {
    let type: UInt8
    let formatVersion: Int64
    let epoch: Int64
    let body: Data?
    let envelopes: Data?
    let enrollmentTag: Data?
    let systemFields: Data

    init(_ record: SyncFetchedRecord) {
        type = record.type.rawValue
        formatVersion = record.formatVersion
        epoch = record.epoch
        body = record.body
        envelopes = record.envelopes
        enrollmentTag = record.enrollmentTag
        systemFields = record.systemFields
    }

    init(_ row: SyncStoredRow, in table: SyncTable) throws { self = try decoded(Self.self, row, table) }

    func record(named name: String) throws -> SyncFetchedRecord {
        guard let type = SyncRecordType(rawValue: type) else { throw refused(.inbound) }
        return SyncFetchedRecord(type: type, name: name, formatVersion: formatVersion, epoch: epoch, body: body,
                                 envelopes: envelopes, enrollmentTag: enrollmentTag, systemFields: systemFields)
    }
}

/// One of this Mac's own envelopes, with what its header binds.
package struct SyncOwnEnvelope: Codable, Equatable, Sendable {
    package let bytes: Data
    /// `T`, for the envelope of this Mac's Add, and its admission for a re-seal.
    package let transcript: Data?
    /// Of a re-seal, which no statement lists: the statement that it was made at.
    package let statement: Data?

    package init(_ envelope: SyncEnvelope, transcript: SyncDigest? = nil) {
        (bytes, self.transcript, statement) = (envelope.bytes, transcript?.rawValue, nil)
    }

    /// This Mac's re-seal of the keys that it keeps (purpose 3).
    package init(_ envelope: SyncEnvelope, resealedAt statement: SyncDigest, by admission: SyncDigest) {
        (bytes, transcript, self.statement) = (envelope.bytes, admission.rawValue, statement.rawValue)
    }
}

/// A signed statement on its way to the server: the exact bytes, stored before the first send, and
/// what its batch carries with them (credential-sync spec → Membership statements → Appending).
package struct SyncPendingAppend: Codable, Equatable, Sendable {
    package let statement: Data
    package let envelopes: Data?
    package let enrollmentTag: Data?
    package let recoveryEnvelope: Data?
    /// The person was told that it failed, so nothing sends it any more. It stays, because the server may have it all the
    /// same. Nil in a row from before there was such a note.
    package var isGivenUp: Bool?

    package init(statement: Data, envelopes: Data?, enrollmentTag: Data?, recoveryEnvelope: Data?) {
        self.statement = statement
        self.envelopes = envelopes
        self.enrollmentTag = enrollmentTag
        self.recoveryEnvelope = recoveryEnvelope
    }
}

/// What the last head of a member says about the chain (credential-sync spec → Freeze and branch choice).
package struct SyncHeadClaim: Codable, Equatable, Sendable {
    package let counter: UInt64
    package let position: UInt32
    package let digest: Data

    package init(_ head: SyncHead) {
        counter = head.counter
        position = head.chainPosition
        digest = head.chainDigest.rawValue
    }
}

/// What the chain pass keeps of one member's heads, in its `sync_heads` row.
package struct SyncHeadRow: Equatable, Sendable {
    package var claim: SyncHeadClaim?
    /// The epoch the last head's record names, while it is beyond this Mac's and the head does not open. Kept here,
    /// it outlives the staged row.
    package var unopened: Int64?

    package init() {}
}

/// Everything the chain is computed from, read in one transaction, except the staged records themselves: of those
/// only the names and sizes, in fetch order, since a pass reads them within its budget.
package struct SyncChainRows: Sendable {
    package let binding: SyncBindingPayload
    package let chain: [SyncFetchedRecord]
    package let envelopes: [SyncOwnEnvelope]
    package let heads: [SyncDigest: SyncHeadRow]
    /// The members of which that row does not open.
    package let unreadableHeads: [SyncDigest]
    package let staged: [SyncStagedRow]
    package let append: SyncPendingAppend?
    /// The bytes of the current recovery envelope, once this Mac keeps one.
    package let recoveryEnvelope: Data?
}

/// What one pass over the chain changes, committed in one transaction.
package struct SyncChainUpdate: Sendable {
    package var statements: [(statement: SyncStatement, record: SyncFetchedRecord)] = []
    package var envelopes: [SyncOwnEnvelope] = []
    package var heads: [SyncDigest: SyncHeadRow] = [:]
    /// The highest entry of this Mac in any head it opened, and the highest counter that an Add of its own names.
    package var ownCounter: UInt64 = 0
    /// The staged rows it is done with.
    package var processed: [Int64] = []
    package var setAside: [SyncSetAsideRecord] = []
    /// By name, what the staged rows say of the records that this Mac could save again.
    package var records: [String: SyncMemberRecordState] = [:]
    /// Every Mac that the chain admits, of a branch not followed too. Empty while there are statements it has not read.
    package var members: [SyncMemberList.Entry] = []
    /// What goes with them.
    package var chain: SyncMemberList.Chain?
    package var admission: SyncDigest
    package var following: SyncDigest
    /// The stored append, once it is on the chain.
    package var appended: SyncStatement?
    /// The stored append lies on a branch this Mac rejected, so it never will be, and it goes.
    package var dropsAppend = false
    /// The child of a fork that the person has just chosen.
    package var chosen: SyncDigest?
    /// With that choice, the newest epoch at the last statement that the path has in common with the one followed until now.
    /// Those above it that this Mac has used are of a branch that it leaves.
    package var leavesEpochsAbove: UInt32?
    /// With that choice, the statement of the recovery key that stands now, if the branch that this Mac leaves had set another
    /// one. The person may have saved only that, and it opens nothing any more.
    package var broughtRecoveryKey: SyncDigest?
    /// This Mac's own departure.
    package var ended: SyncBindingPayload.State?

    package init(admission: SyncDigest, following: SyncDigest) {
        self.admission = admission
        self.following = following
    }
}

/// The coordinator's storage. Each write is one short transaction that first checks its binding, and
/// none takes the agent's exclusive change, so all of them may run under the gate lock.
extension Vault {
    package func stageSyncPage(_ page: SyncInboundPage, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            for record in page.records { try tables.stage(record) }
            for name in page.deletions { try tables.append(.inbound, [name], payload: Data()) }
        }
    }

    /// A scan reads the whole zone, so what an earlier one staged goes first.
    package func clearSyncStage(binding: Data) throws {
        try writeSync(binding) { tables, _ in _ = try tables.delete(.inbound) }
    }

    package func syncTransportState() throws -> Data? {
        try store.readSyncTables { try $0.state(.transport) }
    }

    package func saveSyncTransportState(_ state: Data, binding: Data) throws {
        try writeSync(binding) { tables, _ in try tables.setState(.transport, state) }
    }

    /// Stores the append in place of any earlier one, or, with nil, drops that. One that sets a recovery key is noted as
    /// unsaved with the same commit.
    package func storeSyncAppend(_ append: SyncPendingAppend?, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.deleteAppend()
            guard let append else { return }
            let statement = try SyncStatement(bytes: append.statement)
            try tables.append(.outbound, [statement.recordName.text], payload: SyncOutboundPayload(append: append).encoded())
            if statement.body.recoveryKeysSet != nil { try tables.noteUnsavedRecoveryKey(statement.digest) }
        }
    }

    /// Notes that the person was told that the stored append failed (`SyncPendingAppend.isGivenUp`).
    package func giveUpSyncAppend(binding: Data) throws {
        try writeSync(binding) { tables, _ in
            guard let (sequence, name, append) = try tables.appendRow() else { return }
            var givenUp = append
            givenUp.isGivenUp = true
            try tables.save(.outbound, [sequence, name], payload: SyncOutboundPayload(append: givenUp).encoded())
        }
    }

    package func syncChainRows(binding: Data) throws -> SyncChainRows {
        try store.readSyncTables { tables in
            let heads = try tables.headClaims()
            return SyncChainRows(
                binding: try tables.liveBinding(binding),
                chain: try tables.rows(.chain).map { row in
                    guard case .blob(let raw) = row.columns[0].storage, let digest = SyncDigest(rawValue: raw)
                    else { throw refused(.chain) }
                    return try SyncRawRecordPayload(row, in: .chain).record(named: SyncRecordName.statement(digest).text)
                },
                envelopes: try tables.rows(.envelopes).map { try decoded(SyncOwnEnvelope.self, $0, .envelopes) },
                heads: heads.readable, unreadableHeads: heads.refused,
                staged: try tables.stagedRows(orderedBy: #""sequence""#),
                append: try tables.pendingAppend(), recoveryEnvelope: try tables.ifReadable { try tables.state(.recoveryEnvelope) } ?? nil)
        }
    }

    /// Puts a re-seal in the place of every other envelope, an earlier one included, in one transaction: it holds every key that
    /// this Mac still uses.
    package func replaceSyncEnvelopes(with reseal: SyncOwnEnvelope, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.delete(.envelopes)
            try tables.save(reseal)
        }
    }

    package func updateSyncChain(_ update: SyncChainUpdate, binding id: Data) throws {
        try writeSync(id) { tables, binding in
            for (statement, record) in update.statements {
                try tables.save(.chain, [statement.digest.rawValue, Int64(statement.position), statement.predecessor.rawValue],
                                payload: encoded(SyncRawRecordPayload(record)))
                try tables.deleteSetAside(record.name)
            }
            for own in update.envelopes { try tables.save(own) }
            for (member, head) in update.heads { try tables.saveHeadClaim(head, of: member) }
            try tables.raiseCounters(seen: update.ownCounter)
            for sequence in update.processed { try tables.delete(.inbound, where: ["sequence": sequence]) }
            for record in update.setAside { try tables.mergeSetAside(record) }
            try tables.noteMemberRecords(update.records)
            // The recovery envelope that it issued is this Mac's to keep, and is stored nowhere else.
            if let appended = update.appended, let envelope = try tables.pendingAppend()?.recoveryEnvelope,
               try SyncEnvelope(bytes: envelope).digest == appended.recoveryEnvelope { try tables.setState(.recoveryEnvelope, envelope) }
            // The list outlives a binding, and a join that ends leaves nothing of the library here. A founder's Found is confirmed.
            if binding.isMember || binding.founder != nil, let library = SyncID(rawValue: binding.libraryID) {
                try tables.saveMembers(update.members, chain: update.chain, of: library)
            }
            if update.appended != nil || update.dropsAppend { try tables.deleteAppend() }
            // This Mac's head is due after an Add, and a Rotate or a choice may let the queue go on.
            if update.appended != nil || update.chosen != nil { tables.noteChange() }
            if let epoch = update.leavesEpochsAbove { try tables.leaveEpochs(above: epoch) }
            if let key = update.broughtRecoveryKey { try tables.noteUnsavedRecoveryKey(key) }
            var binding = binding
            (binding.admission, binding.following) = (update.admission.rawValue, update.following.rawValue)
            if let chosen = update.chosen { binding.chosen = (binding.chosen ?? []) + [chosen.rawValue] }
            if let ended = update.ended {
                // A member that has departed keeps the chain, which says how.
                if !binding.isMember { return try tables.endJoin(binding, as: ended) }
                binding.end(as: ended)
            }
            try tables.setState(.binding, binding.encoded())
        }
    }
}

extension SyncTables {
    func stage(_ record: SyncFetchedRecord) throws {
        try append(.inbound, [record.name], payload: encoded(SyncRawRecordPayload(record)))
    }

    fileprivate func save(_ own: SyncOwnEnvelope) throws {
        try save(.envelopes, [SyncEnvelope(bytes: own.bytes).digest.rawValue], payload: encoded(own))
    }

    /// The name of the row in `sync_outbound` starts with `s_`; item sends never do.
    private func appendRows() throws -> [Int64] {
        try Int64.fetchAll(db, sql: #"SELECT "sequence" FROM "sync_outbound" WHERE substr("record_name", 1, 2) = 's_'"#)
    }

    func pendingAppend() throws -> SyncPendingAppend? { try appendRow()?.append }

    fileprivate func appendRow() throws -> (sequence: Int64, name: String, append: SyncPendingAppend)? {
        guard let sequence = try appendRows().first, let row = try row(.outbound, where: ["sequence": sequence]),
              case .string(let name) = row.columns[1].storage,
              let append = try SyncOutboundPayload(encoded: row.payload).append else { return nil }
        return (sequence, name, append)
    }

    func deleteAppend() throws {
        for sequence in try appendRows() { try delete(.outbound, where: ["sequence": sequence]) }
    }

    /// Every item's row of the send queue, unopened.
    func deleteItemSends() throws {
        try db.execute(sql: #"DELETE FROM "sync_outbound" WHERE substr("record_name", 1, 2) <> 's_'"#)
    }
}

private func encoded(_ value: some Encodable) throws -> Data {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    return try encoder.encode(value)
}

private func decoded<T: Decodable>(_ type: T.Type, _ row: SyncStoredRow, _ table: SyncTable) throws -> T {
    guard let value = try? PropertyListDecoder().decode(type, from: row.payload) else { throw refused(table) }
    return value
}

private func refused(_ table: SyncTable) -> SyncStorageError { .rowRefused(table: table.rawValue) }
