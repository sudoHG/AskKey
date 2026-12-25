import AskKeyDevices
import Foundation
import GRDB

/// What was last seen in CloudKit of the record of a statement, or of the recovery envelope.
package enum SyncMemberRecordState: Equatable, Sendable {
    /// As it was appended.
    case whole
    case missing
    /// It opens, but whoever joins could not use it.
    case damaged(systemFields: Data)
    /// It does not open, so it is set aside. Like an item's, it is repaired only once the person has ignored it.
    case setAside
}

/// The repair of one such record. A statement has no row like an item's, so this is kept in `sync_state`, by record name.
private struct SyncMemberRepair: Codable, Equatable {
    var isDue = false
    /// Of the record to replace; nil creates it.
    var systemFields: Data?
    var time: SyncRepairTime?
}

/// A record that needs repair, or that was damaged again after one.
package struct SyncMemberRecordRepair: Equatable, Sendable {
    package let name: SyncRecordName
    /// Of the record to replace; nil creates it.
    package let systemFields: Data?
    package let isNeeded: Bool
    /// It is needed, and may go now.
    package let isDue: Bool
    /// As `SyncRepairs.repeatedCount`.
    package let isRepeated: Bool
}

/// Repair of statement records and of the current recovery envelope (credential-sync spec → Sending → Repair). Both are saved
/// again as `sync_chain` and `sync_state` have them. The chain pass says what it found of each record that it knows, in the
/// commit that lets the staged rows go, so nothing is lost between the two.
extension Vault {
    /// Of the records `names`, in this order, those that need repair, or did so again after one. One that a stored append still
    /// sends is not among them, nor one that was set aside and not ignored, nor one of which a staged copy waits.
    package func syncMemberRepairs(of names: [SyncRecordName], at now: Date) throws -> [SyncMemberRecordRepair] {
        try store.readSyncTables { tables in
            let stored = try tables.memberRepairs(), appending = try tables.pendingAppend().map { try SyncStatement(bytes: $0.statement).recordName }
            return try names.compactMap { name in
                // A marker that does not open is one that nobody ignored.
                guard name != appending, let marker = try tables.ifReadable({ try tables.setAsideRecord(name.text) }),
                      marker?.ignored != false, try !tables.hasStaged(name.text) else { return nil }
                let repair = stored[name.text], isNeeded = marker != nil || repair?.isDue == true
                let isRepeated = repair?.time?.hasFailed(at: now, needsRepair: isNeeded) == true
                guard isNeeded || isRepeated else { return nil }
                return SyncMemberRecordRepair(name: name, systemFields: marker.map(\.systemFields) ?? repair?.systemFields, isNeeded: isNeeded,
                                              isDue: isNeeded && repair?.time?.isOver(at: now) ?? true, isRepeated: isRepeated)
            }
        }
    }

    /// A statement's record with every field, as it is kept for repair.
    package func syncChainRecord(of digest: SyncDigest) throws -> SyncFetchedRecord? {
        try store.readSyncTables { tables in
            try tables.row(.chain, where: ["digest": digest.rawValue]).map {
                try SyncRawRecordPayload($0, in: .chain).record(named: SyncRecordName.statement(digest).text)
            }
        }
    }

    package func syncRecoveryEnvelope() throws -> Data? {
        try store.readSyncTables { tables in try tables.ifReadable { try tables.state(.recoveryEnvelope) } ?? nil }
    }

    /// The last step before the transport takes the repair: its hour begins.
    package func handOverSyncMemberRepair(_ name: SyncRecordName, at now: Date, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.changeMemberRepairs { $0[name.text, default: .init()].time = SyncRepairTime(at: now, after: $0[name.text]?.time) }
        }
    }

    /// What the answer to a repair says of the record.
    package func noteSyncMemberRecord(_ name: SyncRecordName, _ state: SyncMemberRecordState, binding: Data) throws {
        try writeSync(binding) { tables, _ in try tables.noteMemberRecords([name.text: state]) }
    }
}

extension SyncTables {
    /// Whatever opens, or is not there, is not set aside any more.
    func noteMemberRecords(_ states: [String: SyncMemberRecordState]) throws {
        for (name, state) in states where state != .setAside { try deleteSetAside(name) }
        try changeMemberRepairs { repairs in
            for (name, state) in states {
                var repair = repairs[name] ?? .init()
                switch state {
                case .whole:
                    (repair.isDue, repair.systemFields) = (false, nil)
                    repair.time?.hasLanded = true
                case .missing: (repair.isDue, repair.systemFields) = (true, nil)
                case .damaged(let fields): (repair.isDue, repair.systemFields) = (true, fields)
                case .setAside: (repair.isDue, repair.systemFields) = (false, nil)
                }
                repairs[name] = repair == .init() ? nil : repair
            }
        }
    }

    /// The record is noted as missing or damaged.
    func needsRepair(_ name: String) throws -> Bool { try memberRepairs()[name]?.isDue == true }

    func hasMemberRepair(_ matches: (String) -> Bool) throws -> Bool { try memberRepairs().keys.contains(where: matches) }

    /// Of records that nobody saves again.
    func forgetMemberRepairs(_ matches: (String) -> Bool) throws {
        try changeMemberRepairs { repairs in repairs = repairs.filter { !matches($0.key) } }
    }

    /// A row that does not open says nothing, and the next change replaces it: the records are looked at again as they come.
    /// It may have said that the recovery envelope is missing, so the one that this Mac keeps does not count as saved until it
    /// was saved again.
    fileprivate func memberRepairs() throws -> [String: SyncMemberRepair] {
        if let row = try ifReadable({ try state(.repairs) }) {
            guard let row else { return [:] }
            if let repairs = try? PropertyListDecoder().decode([String: SyncMemberRepair].self, from: row) { return repairs }
        }
        guard let kept = try keptRecoveryEnvelope()?.digest else { return [:] }
        return [SyncRecordName.recoveryEnvelope(kept).text: SyncMemberRepair(isDue: true)]
    }

    fileprivate func changeMemberRepairs(_ change: (inout [String: SyncMemberRepair]) -> Void) throws {
        let stored = try memberRepairs()
        var repairs = stored
        change(&repairs)
        if repairs != stored { try setState(.repairs, PropertyListEncoder().encode(repairs)) }
    }
}
