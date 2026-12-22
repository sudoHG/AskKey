import AskKeyDevices
import Foundation
import GRDB

/// A record as `sync_inbound` and `sync_chain` keep it: every field the server returned.
private struct SyncRawRecordPayload: Codable {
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

    func record(named name: String) -> SyncFetchedRecord? {
        SyncRecordType(rawValue: type).map {
            SyncFetchedRecord(type: $0, name: name, formatVersion: formatVersion, epoch: epoch, body: body,
                              envelopes: envelopes, enrollmentTag: enrollmentTag, systemFields: systemFields)
        }
    }
}

/// A row of `sync_inbound`. Without a record, the server reported a deletion.
package struct SyncStagedRecord: Sendable {
    package let sequence: Int64
    package let name: String
    package let record: SyncFetchedRecord?
}

/// One of this Mac's own envelopes, with what its header binds.
package struct SyncOwnEnvelope: Codable, Equatable, Sendable {
    package let bytes: Data
    /// `T`, for the envelope of this Mac's Add.
    package let transcript: Data?

    package init(_ envelope: SyncEnvelope, transcript: SyncDigest? = nil) {
        bytes = envelope.bytes
        self.transcript = transcript?.rawValue
    }
}

/// A signed statement on its way to the server: the exact bytes, stored before the first send, and
/// what its batch carries with them (credential-sync spec → Membership statements → Appending).
package struct SyncPendingAppend: Codable, Equatable, Sendable {
    package let statement: Data
    package let envelopes: Data?
    package let enrollmentTag: Data?
    package let recoveryEnvelope: Data?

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

/// Everything the chain is computed from, read in one transaction.
package struct SyncChainRows: Sendable {
    package let binding: SyncBindingPayload
    package let chain: [SyncFetchedRecord]
    package let envelopes: [SyncOwnEnvelope]
    package let claims: [SyncDigest: SyncHeadClaim]
    /// The staged records other than items, which this reader leaves alone.
    package let staged: [SyncStagedRecord]
    package let append: SyncPendingAppend?
}

/// What one pass over the chain changes, committed in one transaction.
package struct SyncChainUpdate: Sendable {
    package var statements: [(statement: SyncStatement, record: SyncFetchedRecord)] = []
    package var envelopes: [SyncOwnEnvelope] = []
    package var claims: [SyncDigest: SyncHeadClaim] = [:]
    /// The staged rows it is done with.
    package var processed: [Int64] = []
    package var setAside: [SyncSetAsideRecord] = []
    package var admission: SyncDigest
    package var following: SyncDigest
    /// The stored append, once it is on the chain.
    package var appended: SyncStatement?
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
            for record in page.records {
                try tables.append(.inbound, [record.name], payload: encoded(SyncRawRecordPayload(record)))
            }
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

    /// Stores the append in place of any earlier one, or, with nil, drops that.
    package func storeSyncAppend(_ append: SyncPendingAppend?, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.deleteAppend()
            guard let append else { return }
            let name = try SyncStatement(bytes: append.statement).recordName.text
            try tables.append(.outbound, [name], payload: SyncOutboundPayload(append: append).encoded())
        }
    }

    package func syncChainRows(binding: Data) throws -> SyncChainRows {
        try store.readSyncTables { tables in
            SyncChainRows(
                binding: try tables.liveBinding(binding),
                chain: try tables.rows(.chain).map { row in
                    guard case .blob(let raw) = row.columns[0].storage, let digest = SyncDigest(rawValue: raw),
                          let record = try decoded(SyncRawRecordPayload.self, row, .chain)
                              .record(named: SyncRecordName.statement(digest).text) else { throw refused(.chain) }
                    return record
                },
                envelopes: try tables.rows(.envelopes).map { try decoded(SyncOwnEnvelope.self, $0, .envelopes) },
                claims: try Dictionary(uniqueKeysWithValues: tables.rows(.heads).map { row in
                    guard case .blob(let raw) = row.columns[0].storage, let member = SyncDigest(rawValue: raw) else {
                        throw refused(.heads)
                    }
                    return (member, try decoded(SyncHeadClaim.self, row, .heads))
                }),
                staged: try tables.stagedNames().filter { !$0.name.hasPrefix("i_") }.compactMap { sequence, name in
                    guard let row = try tables.row(.inbound, where: ["sequence": sequence]) else { return nil }
                    return SyncStagedRecord(sequence: sequence, name: name, record: row.payload.isEmpty ? nil
                        : try decoded(SyncRawRecordPayload.self, row, .inbound).record(named: name))
                },
                append: try tables.pendingAppend())
        }
    }

    package func updateSyncChain(_ update: SyncChainUpdate, binding id: Data) throws {
        try writeSync(id) { tables, binding in
            for (statement, record) in update.statements {
                try tables.save(.chain, [statement.digest.rawValue, Int64(statement.position), statement.predecessor.rawValue],
                                payload: encoded(SyncRawRecordPayload(record)))
                try tables.deleteSetAside(record.name)
            }
            for own in update.envelopes {
                try tables.save(.envelopes, [SyncEnvelope(bytes: own.bytes).digest.rawValue], payload: encoded(own))
            }
            for (member, claim) in update.claims { try tables.save(.heads, [member.rawValue], payload: encoded(claim)) }
            for sequence in update.processed { try tables.delete(.inbound, where: ["sequence": sequence]) }
            for record in update.setAside { try tables.mergeSetAside(record) }
            if update.appended != nil { try tables.deleteAppend() }
            var binding = binding
            (binding.admission, binding.following) = (update.admission.rawValue, update.following.rawValue)
            if let ended = update.ended { binding.state = ended }
            try tables.setState(.binding, binding.encoded())
        }
    }

    private func writeSync(_ binding: Data, _ body: (SyncTables, SyncBindingPayload) throws -> Void) throws {
        try store.writeSyncTables { try body($0, try $0.liveBinding(binding)) }
    }
}

extension SyncTables {
    /// The name of the row in `sync_outbound` starts with `s_`; item sends never do.
    private func appendRows() throws -> [Int64] {
        try Int64.fetchAll(db, sql: #"SELECT "sequence" FROM "sync_outbound" WHERE substr("record_name", 1, 2) = 's_'"#)
    }

    func pendingAppend() throws -> SyncPendingAppend? {
        try appendRows().first.flatMap { try row(.outbound, where: ["sequence": $0]) }
            .flatMap { try SyncOutboundPayload(encoded: $0.payload).append }
    }

    func deleteAppend() throws {
        for sequence in try appendRows() { try delete(.outbound, where: ["sequence": sequence]) }
    }

    fileprivate func stagedNames() throws -> [(sequence: Int64, name: String)] {
        try Row.fetchAll(db, sql: #"SELECT "sequence", "record_name" FROM "sync_inbound" ORDER BY "sequence""#)
            .map { ($0[0], $0[1]) }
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
