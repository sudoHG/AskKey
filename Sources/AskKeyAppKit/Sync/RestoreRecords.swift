import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// The staged heads and items of a library, judged on the chain of a restore. One record is open at a time.
struct SyncRestoreRecords {
    /// By admission: the newest head of each current member, unless it follows a side of a fork that was not chosen, and the
    /// final head of each Mac that left with one.
    let heads: [SyncDigest: SyncHead]
    /// The newest copy of each item that verifies, whatever its verdict.
    private(set) var items: [SyncID: SyncMergeRecord] = [:]
    /// The items without such a copy.
    private(set) var unreadable = Set<SyncID>()
    /// Those whose newest copy only an update opens.
    private(set) var newer = Set<SyncID>()
    /// How many heads that are due are not there or do not open, and how many records other than items only an update opens.
    let missingHeads: Int, otherNewer: Int
    let eligibility: SyncEligibility

    /// `rows` come in fetch order for each record. It ends early if its task is cancelled.
    init(_ rows: [SyncStagedRow], on chain: SyncChain, rejected: SyncRejectedStatements, epochKeys: [UInt32: SymmetricKey],
         load: (SyncStagedRow) throws -> SyncFetchedRecord) throws {
        let state = chain.state, finals = SyncEligibility(state: state)
        let admissions = Dictionary(uniqueKeysWithValues: state.admissions.map { ($0.member.headID, $0) })
        // By admission too, those that are due and say nothing yet, and whether an update would read them.
        var heads: [SyncDigest: SyncHead] = [:], unread: [SyncDigest: Bool] = [:], newerNames = Set<String>()
        for admission in state.admissions {
            if case .left(_, .some)? = admission.departure?.cause, admission.departure?.rotate == nil { unread[admission.digest] = false }
        }
        for row in rows {
            try Task.checkCancellation()
            try autoreleasepool {
                switch SyncRecordName(text: row.name) {
                case .head(let id)?:
                    guard let member = admissions[id] else { return }
                    let record = try load(row), reading = record.head(of: member, on: chain, epochKeys: epochKeys)
                    // What it lists is not of this library as the person chose it.
                    guard !member.isCurrent || !rejected.explains(reading, epoch: record.epoch, of: member, on: chain) else {
                        unread[member.digest] = nil
                        return
                    }
                    if case .head(let head) = reading {
                        let known = heads[member.digest]?.counter ?? 0
                        guard member.isCurrent ? head.counter > known : finals.isFinalHead(head) else { return }
                        (heads[member.digest], unread[member.digest]) = (head, nil)
                    } else if heads[member.digest] == nil, member.isCurrent || unread[member.digest] != nil {
                        unread[member.digest] = if case .newer = reading { true } else { false }
                    }
                case nil where !row.name.hasPrefix("s_") && !row.name.hasPrefix("r_"):
                    if try load(row).formatVersion > Int64(SyncLabel.formatVersion) { newerNames.insert(row.name) }
                case .item?, .statement?, .recoveryEnvelope?, .tip?, nil: return
                }
            }
        }
        self.heads = heads
        missingHeads = unread.values.count { !$0 }
        otherNewer = unread.count - missingHeads + newerNames.count
        eligibility = SyncEligibility(state: state, finalHeads: Array(heads.values))
        for row in rows {
            guard case .item(let id)? = SyncRecordName(text: row.name) else { continue }
            try Task.checkCancellation()
            try autoreleasepool {
                switch try load(row).item(on: chain, epochKeys: epochKeys) {
                case .version(let version, let wrapEpoch):
                    let verdict = eligibility.verdict(for: version, wrapEpoch: wrapEpoch)
                    if case .setAside = verdict { break }
                    newer.remove(id)
                    items[id] = SyncMergeRecord(row: row, itemID: id, kind: version.kind, digest: version.digest, verdict: verdict)
                case .newer:
                    newer.insert(id)
                    items[id] = nil
                case .malformed, .unopened: break
                }
                if items[id] == nil, !newer.contains(id) { unreadable.insert(id) } else { unreadable.remove(id) }
            }
        }
    }
}

private extension SyncRejectedStatements {
    /// Whether a head reads like this because its member follows a branch that is not this chain's.
    func explains(_ reading: SyncHeadReading, epoch: Int64, of member: SyncAdmission, on chain: SyncChain) -> Bool {
        switch reading {
        case .head(let head): contains(head.chainDigest, on: chain)
        case .keyMissing, .unopened: gave(epoch, to: member.digest)
        case .newer, .malformed, .foreign: false
        }
    }
}
