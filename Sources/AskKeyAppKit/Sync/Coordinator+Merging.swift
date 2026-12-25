import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// By name, a digest of what each head record holds; empty for one that is not there.
typealias SyncHeadMarks = [SyncRecordName: Data]

/// What a complete scan says about the merge of a joining Mac whose Add is on the chain.
enum SyncMergeAnswer: Sendable {
    case plan(SyncMergePlan)
    /// Nothing but a head is missing that says what the library holds: the one of the Mac that added this one, or once that
    /// is gone, any member's. `heads` are the records to ask for, as the scan has them. `needsUpdate`: one is there, in a
    /// format that only an update reads.
    case awaitingHead(SyncHeadMarks, from: String, needsUpdate: Bool)
    /// A version that such a head lists, an envelope or a readable statement is missing, or a head speaks against the chain.
    case incomplete(from: String)
    case needsUpdate
    case forkOpen([SyncOpenFork])
    /// The chain says that this Mac is no member any more, so its binding has ended.
    case ended
}

/// What a joining Mac asks of the library once its Add is on the chain (credential-sync spec → Joining and the merge plan).
extension SyncCoordinator {
    /// What a joining Mac asks for while it waits: the tip record's sealed bytes as CloudKit has them now, which every new
    /// statement changes, or nil while there is none, and in the same request these heads.
    func marks(of heads: [SyncRecordName]) async throws -> (tip: Data?, heads: SyncHeadMarks) {
        try await serialized { (turn: borrowing Turn) in
            let records = try await self.fetchRecords(named: [.tip] + heads, turn)
            return (records[.tip].map { $0.body ?? Data() }, heads.reduce(into: [:]) { $0[$1] = records[$1].mark })
        }
    }

    /// The plan of the merge, or why there is none yet. The scan that has just found the Add serves the first one too.
    func planMerge() async throws -> SyncMergeAnswer {
        try await serialized { (turn: borrowing Turn) in
            if !self.isComplete { try await self.read(turn) }
            switch try self.readLibrary() {
            case .complete(let inventory): return .plan(try self.vault.planSyncMerge(inventory))
            case .answer(let answer): return answer
            }
        }
    }

    /// Reads the library once more and merges exactly as `plan` says, for the management session `session`. Nil once this
    /// Mac is a member. Any answer, like an error, means that no credential was written, and says what the library that was
    /// just read allows. `isWanted` is asked when the transaction begins, under the gate lock, and not after that.
    func merge(_ plan: SyncMergePlan, allowRemote: Bool, in session: UInt64,
               while isWanted: @escaping @Sendable () -> Bool) async throws -> SyncMergeAnswer? {
        try await serialized { (turn: borrowing Turn) in
            try await self.read(turn)
            let inventory: SyncMergeInventory
            switch try self.readLibrary() {
            case .complete(let library): inventory = library
            case .answer(let answer): return answer
            }
            let permit = try turn.checked { try self.permit(while: isWanted) }
            do {
                // Outside `turn.checked`: it takes the exclusive change first.
                try self.vault.commitSyncMerge(plan, with: inventory, allowRemote: allowRemote, session: session, under: permit)
                return nil
            } catch SyncMergeError.changed {
                return .plan(try self.vault.planSyncMerge(inventory))
            }
        }
    }

    private enum Reading {
        case complete(SyncMergeInventory)
        case answer(SyncMergeAnswer)
    }

    /// The library as the last complete scan has staged it, once all of it is here (credential-sync spec → Joining and the
    /// merge plan, *planning*). `SyncChainPass.mayStillGrow` does not count: a statement whose predecessor nobody has, which
    /// a Mac that was removed can save, would keep every other Mac out for good.
    private func readLibrary() throws -> Reading {
        guard let pass, pass.update.ended == nil else { return .answer(.ended) }
        let chain = pass.chain, state = chain.state
        guard let own = state.admission(pass.update.admission), let adder = own.addedBy.flatMap(state.admission),
              case .add(_, _, let addedAt)? = chain.statement(at: own.position)?.body else { throw SyncMergeError.refused }
        if pass.needsNewerVersion { return .answer(.needsUpdate) }
        if chain.hasOpenFork { return .answer(.forkOpen(try openForks)) }
        let others = state.members.filter { $0.digest != own.digest }
        let expected = adder.isCurrent ? adder : others.first ?? adder
        if let author = chain.path.first(where: { pass.missingEnvelopes.contains($0.digest) })?.signer ?? pass.evidence.keys.min() {
            return .answer(.incomplete(from: (state.admission(author) ?? expected).member.displayName))
        }
        guard pass.damaged.isEmpty else { return .answer(.incomplete(from: expected.member.displayName)) }

        let rows = try vault.syncStagedRows(binding: bindingID), heads = try readHeads(rows, pass)
        var counted: [SyncHead]
        if adder.isCurrent {
            // It sends that one only once CloudKit has everything that it can still upload.
            counted = heads.newest.values.filter { $0.memberAdmission == adder.digest && $0.counter >= addedAt }
        } else if let last = heads.final[adder.digest] {
            counted = [last]
        } else {
            counted = (Array(heads.newest.values) + heads.final.values).filter { $0.chainPosition >= own.position && chain.has($0) }
                .sorted { $0.memberAdmission < $1.memberAdmission }
        }
        if counted.isEmpty, adder.isCurrent || !others.isEmpty {
            let awaited = adder.isCurrent ? [adder] : others
            let marks = awaited.reduce(into: SyncHeadMarks()) { marks, member in
                let name = SyncRecordName.head(member.member.headID)
                marks[name] = heads.marks[name] ?? Data()
            }
            return .answer(.awaitingHead(marks, from: expected.member.displayName,
                                         needsUpdate: awaited.contains { heads.newer.contains($0.digest) }))
        }

        let eligibility = SyncEligibility(state: state, finalHeads: Array(heads.final.values))
        let (records, newerRecords, missing) = try readItems(rows, pass, eligibility, listedBy: counted)
        if let first = missing.first, missing.count == counted.count {
            return .answer(.incomplete(from: (state.admission(first) ?? expected).member.displayName))
        }
        let keys = pass.keyring.epochKeys
        return .complete(SyncMergeInventory(
            binding: bindingID, libraryID: libraryID, tip: chain.tip.digest, ownDevice: counters.device, ownName: own.member.displayName,
            eligibility: eligibility, records: records, newerRecords: newerRecords) { staged in
                guard let record = staged.record, case .version(let version, let epoch) = record.item(on: chain, epochKeys: keys) else {
                    throw SyncMergeError.changed
                }
                return SyncInboundItem(version: version, wrapEpoch: epoch, systemFields: record.systemFields)
            })
    }

    private struct Heads {
        /// The last one of each current member that fits the chain. One that follows a branch this Mac rejected says nothing
        /// about the library here, and until its Mac has chosen too, it counts as not updated.
        var newest: [SyncDigest: SyncHead] = [:]
        /// The ones that the Leaves name. A joining Mac stores no heads, so they are in the stage alone.
        var final: [SyncDigest: SyncHead] = [:]
        /// The members with one that only an update reads.
        var newer = Set<SyncDigest>()
        var marks: SyncHeadMarks = [:]
    }

    private func readHeads(_ rows: [SyncStagedRow], _ pass: SyncChainPass) throws -> Heads {
        let chain = pass.chain, eligibility = SyncEligibility(state: chain.state)
        let members = Dictionary(uniqueKeysWithValues: chain.state.admissions.map { (SyncRecordName.head($0.member.headID).text, $0) })
        var heads = Heads()
        for row in rows {
            guard let member = members[row.name] else { continue }
            try autoreleasepool {
                guard let record = try load(row).record else { return }
                heads.marks[.head(member.member.headID)] = Optional(record).mark
                switch record.head(of: member, on: chain, epochKeys: pass.keyring.epochKeys) {
                case .head(let head) where member.departure != nil:
                    if eligibility.isFinalHead(head) { heads.final[member.digest] = head }
                case .head(let head):
                    guard chain.has(head), head.counter > heads.newest[member.digest]?.counter ?? 0 else { return }
                    heads.newest[member.digest] = head
                    heads.newer.remove(member.digest)
                case .newer: heads.newer.insert(member.digest)
                case .malformed, .keyMissing, .unopened, .foreign: break
                }
            }
        }
        return heads
    }

    /// Opens one item after another, and keeps the last copy of each that counts. A listed version is here if a copy covers
    /// it, also one that is held or waits, but not one that Receiving would set aside, or if only an update reads its record.
    /// `missing` are the authors of the `heads` that list another one.
    private func readItems(_ rows: [SyncStagedRow], _ pass: SyncChainPass, _ eligibility: SyncEligibility,
                           listedBy heads: [SyncHead]) throws -> (records: [SyncMergeRecord], newer: Int, missing: [SyncDigest]) {
        var missing = heads.map { Dictionary($0.versions.map { ($0.itemID, $0) }) { first, _ in first } }
        var records = [SyncID: SyncMergeRecord](), newer = Set<SyncID>()
        for row in rows {
            guard case .item(let item)? = SyncRecordName(text: row.name) else { continue }
            try autoreleasepool {
                guard let record = try load(row).record else { return }
                switch record.item(on: pass.chain, epochKeys: pass.keyring.epochKeys) {
                case .version(let version, let wrapEpoch):
                    let verdict = eligibility.verdict(for: version, wrapEpoch: wrapEpoch)
                    if case .setAside = verdict { return }
                    records[item] = SyncMergeRecord(row: row, itemID: item, kind: version.kind, digest: version.digest, verdict: verdict)
                    let here = SyncHead.Version(itemID: item, vector: version.vector, digest: version.digest)
                    for index in missing.indices where missing[index][item].map(here.covers) == true { missing[index][item] = nil }
                case .newer:
                    newer.insert(item)
                    for index in missing.indices { missing[index][item] = nil }
                case .malformed, .unopened: break
                }
            }
        }
        return (Array(records.values), newer.subtracting(records.keys).count,
                zip(heads, missing).filter { !$1.isEmpty }.map(\.0.memberAdmission))
    }
}

private extension SyncChain {
    /// The statement that the head was written about is on the path.
    func has(_ head: SyncHead) -> Bool { statement(at: head.chainPosition)?.digest == head.chainDigest }
}

private extension Optional<SyncFetchedRecord> {
    var mark: Data { map { Data(SHA256.hash(data: $0.body ?? Data())) } ?? Data() }
}
