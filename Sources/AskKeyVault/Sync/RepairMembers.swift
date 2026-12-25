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

package struct SyncMemberRepairs: Equatable, Sendable {
    /// Those that may go now, in the order asked for, each with the system fields of the record to replace.
    package var due: [(name: SyncRecordName, systemFields: Data?)] = []
    /// As in `SyncRepairs`.
    package var waitingCount = 0
    package var repeatedCount = 0

    package static func == (one: Self, other: Self) -> Bool {
        one.due.elementsEqual(other.due) { $0 == $1 } && one.waitingCount == other.waitingCount && one.repeatedCount == other.repeatedCount
    }
}

/// Repair of statement records and of the current recovery envelope (credential-sync spec → Sending → Repair). Both are saved
/// again as `sync_chain` and `sync_state` have them. The chain pass says what it found of each record that it knows, in the
/// commit that lets the staged rows go, so nothing is lost between the two.
extension Vault {
    /// Of the records `names`, those that need repair. One that a stored append still sends is not among them, nor one that
    /// was set aside and not ignored.
    package func syncMemberRepairs(of names: [SyncRecordName], at now: Date) throws -> SyncMemberRepairs {
        try store.readSyncTables { tables in
            let stored = try tables.memberRepairs(), appending = try tables.pendingAppend().map { try SyncStatement(bytes: $0.statement).recordName }
            var repairs = SyncMemberRepairs()
            for name in names where name != appending {
                // A marker that does not open is one that nobody ignored.
                guard let marker = try tables.ifReadable({ try tables.setAsideRecord(name.text) }), marker?.ignored != false else { continue }
                let repair = stored[name.text], needsRepair = marker != nil || repair?.isDue == true
                if needsRepair {
                    repairs.waitingCount += 1
                    if repair?.time?.isOver(at: now) ?? true { repairs.due.append((name, marker.map(\.systemFields) ?? repair?.systemFields)) }
                }
                if repair?.time?.hasFailed(at: now, needsRepair: needsRepair) == true { repairs.repeatedCount += 1 }
            }
            return repairs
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

    /// A row that does not open says nothing, and the next change replaces it: the records are looked at again as they come.
    fileprivate func memberRepairs() throws -> [String: SyncMemberRepair] {
        try ifReadable { try state(.repairs) }?.flatMap { try? PropertyListDecoder().decode([String: SyncMemberRepair].self, from: $0) } ?? [:]
    }

    fileprivate func changeMemberRepairs(_ change: (inout [String: SyncMemberRepair]) -> Void) throws {
        let stored = try memberRepairs()
        var repairs = stored
        change(&repairs)
        if repairs != stored { try setState(.repairs, PropertyListEncoder().encode(repairs)) }
    }
}
