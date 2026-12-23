import AskKeyDevices
import AskKeyVault
import Foundation

/// One pass over the staged heads (credential-sync spec → Receiving, step 3). It runs after the chain step, whose
/// evidence it leaves alone, and before the departures and the items, because a Leave's final head says which of the
/// leaver's versions still count. Like `SyncItemPass` it keeps nothing between passes: each batch stores what it read
/// and lets the rows go in one transaction under `permit`.
struct SyncHeadPass {
    let vault: Vault
    let binding: Data
    let permit: SyncPermit
    let chain: SyncChainPass
    /// The fetch before it staged everything.
    let isComplete: Bool
    /// The most sealed bytes it holds at once.
    let budget: Int

    /// Returns how many heads stay staged because the chain may still explain them.
    func run() throws -> Int {
        let members = Dictionary(uniqueKeysWithValues: chain.chain.state.admissions.map { (SyncRecordName.head($0.member.headID).text, $0) })
        var counters = try vault.syncHeadCounters()
        // By record name, the rows that stay: those that the chain may still explain, and the last one that only an update
        // reads. Only a newer head takes their place. An older copy, which the server can send again at any time, does not.
        var undecided: [String: [Int64]] = [:], newer: [String: Int64] = [:]
        let rows = try vault.syncStagedRows(binding: binding).filter { row in
            if case .head? = SyncRecordName(text: row.name) { true } else { false }
        }
        for batch in SyncStagedRow.batches(rows, limit: budget) {
            var settlement = SyncHeadSettlement()
            func verified(_ row: SyncStagedRow) {
                settlement.verified.insert(row.name)
                settlement.setAside[row.name] = nil
            }
            for row in batch {
                switch try autoreleasepool(invoking: { try read(row, of: members[row.name], counters) }) {
                case .newest(let head, let fields):
                    counters[head.memberAdmission] = head.counter
                    settlement.read[head.memberAdmission] = (head, fields)
                    settlement.processed += (undecided.removeValue(forKey: row.name) ?? []) + [row.sequence]
                    settlement.processed += [newer.removeValue(forKey: row.name)].compactMap { $0 }
                    verified(row)
                case .verified:
                    settlement.processed.append(row.sequence)
                    verified(row)
                case .ignored, .deletion: settlement.processed.append(row.sequence)
                case .setAside(let fields):
                    settlement.processed.append(row.sequence)
                    settlement.verified.remove(row.name)
                    settlement.setAside[row.name] = SyncSetAsideRecord(recordName: row.name, systemFields: fields)
                case .newer:
                    // One of them is enough for the update, or a Mac that stays behind would keep every head from then on.
                    if let earlier = newer.updateValue(row.sequence, forKey: row.name) { settlement.processed.append(earlier) }
                case .undecided: undecided[row.name, default: []].append(row.sequence)
                }
            }
            try permit.checked { try vault.settleSyncHeads(settlement, binding: binding) }
        }
        return undecided.count
    }

    /// Before and after the items of a pass: a head that names a wrong original for a branch that is here breaks a rule. A
    /// final head that does grants nothing in this pass, and an item of this pass may be the branch.
    func checkBranches() throws {
        try permit.checked { _ = try vault.setAsideSyncHeadsOverBranches(binding: binding) }
    }

    /// The final heads of the Macs that left, for `SyncEligibility`, which asks each Leave for the one it names.
    static func finalHeads(_ state: SyncChainState, in vault: Vault) throws -> [SyncHead] {
        try vault.syncHeads(of: state.admissions.filter {
            if case .left(_, .some)? = $0.departure?.cause { true } else { false }
        }.map(\.digest))
    }

    private enum Fate {
        /// Its member's newest so far, or the final head that its Leave names.
        case newest(SyncHead, systemFields: Data)
        /// A member signed it, but it says nothing new: an older one, one on a branch this Mac rejected, or one of a
        /// departed member's that no Leave names.
        case verified
        /// Another Mac's record that this one cannot judge, and never will.
        case ignored
        case setAside(systemFields: Data?)
        /// It stays: only an update reads it.
        case newer
        /// It stays: it does not open, or no member has its ID, and the chain may still explain that.
        case undecided
        /// The server no longer has the record. That takes back nothing that a head said.
        case deletion
    }

    private func read(_ row: SyncStagedRow, of member: SyncAdmission?, _ counters: [SyncDigest: UInt64]) throws -> Fate {
        // Asked before the row is loaded, for the oldest epoch: the names of no member may be a flood.
        if member == nil, !chain.isCurrent(afterCompleteFetch: isComplete, for: 1) { return .undecided }
        let staged: SyncFetchedRecord?
        do {
            staged = try vault.syncStagedRecord(row, binding: binding).record
        } catch SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue) {
            // No later pass reads it either; the member's next head replaces it.
            return .setAside(systemFields: nil)
        }
        guard let record = staged else { return .deletion }
        guard record.formatVersion <= Int64(SyncLabel.formatVersion) else { return .newer }
        guard let member else {
            // Below a statement this Mac does not follow, another Mac may have been assigned the ID.
            return chain.chain.admitted.count > chain.chain.path.count ? .ignored : .setAside(systemFields: record.systemFields)
        }
        guard let name = record.recordName, let body = record.body else { return .setAside(systemFields: record.systemFields) }
        let state = chain.chain.state, libraryID = chain.chain.libraryID
        let key = UInt32(exactly: record.epoch).flatMap { epoch in chain.keyring.epochKeys[epoch].map { (epoch, $0) } }
        guard let (epoch, epochKey) = key,
              let opened = try? SyncHead.open(
                  record: body, name: name, libraryID: libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                  contentKey: SyncKeys.contentKey(epochKey: epochKey, libraryID: libraryID, epoch: epoch)) else {
            guard chain.isCurrent(afterCompleteFetch: isComplete, for: record.epoch) else { return .undecided }
            // Nobody wraps a departed member's head again, so its epoch may have ended before this Mac joined.
            return key == nil && member.departure != nil ? .ignored : .setAside(systemFields: record.systemFields)
        }
        guard case .current(let head) = opened else { return .newer }
        guard head.memberAdmission == member.digest, head.hasValidSignature(from: member.card) else {
            return .setAside(systemFields: record.systemFields)
        }
        let counts: Bool = member.departure == nil
            ? head.counter > counters[member.digest] ?? 0 && !chain.rejected.contains(head.chainDigest, on: chain.chain)
            : SyncEligibility(state: state).isFinalHead(head)
        return counts ? .newest(head, systemFields: record.systemFields) : .verified
    }
}

extension SyncChainPass {
    /// This Mac's own head (credential-sync spec → Heads): how far it follows the chain, and what of its library CloudKit
    /// has saved. `counter` is asked last, because each one is given out once.
    func makeHead(of vault: Vault, counter: () throws -> UInt64, at date: Date, identity: any DeviceIdentity) throws -> SyncHead {
        guard let own = chain.state.admission(update.admission), own.isCurrent else { throw SyncCoordinatorError.changeNoLongerApplies }
        guard keyring.epochKeys[chain.state.newestEpoch] != nil else { throw SyncCoordinatorError.epochKeyMissing }
        let lists = try vault.syncHeadLists(libraryID: chain.libraryID)
        return try SyncHead.make(libraryID: chain.libraryID, headID: own.member.headID, memberAdmission: own.digest, counter: counter(),
                                 epoch: chain.state.newestEpoch, chainPosition: chain.tip.position, chainDigest: chain.tip.digest,
                                 writtenAt: date, versions: lists.versions, branches: lists.branches, identity: identity)
    }
}
