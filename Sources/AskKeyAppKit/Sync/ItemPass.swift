import AskKeyDevices
import AskKeyVault
import Foundation

/// One pass over the staged items (credential-sync spec → Receiving), after the chain step has committed. It keeps
/// nothing of its own between passes: what is still to be done follows from what is stored, so a pass that stops
/// anywhere is made good by the next one, of this process or another. Its commits, in order, and what a stop after
/// each leaves:
///
/// 1. The chain step (`SyncCoordinator.follow`), and the heads (`SyncHeadPass`). The departures the chain brought, or a
///    choice, are not settled yet, which the binding says (`departuresSettled` is not the tip), so the next pass
///    withdraws first.
/// 2. The withdrawal's own steps, which replayed find the same versions held, then the mark that settles it. After a
///    choice that left the branch this Mac had followed, step 6 sets the mark, and each pass until then withdraws again.
/// 3. For each batch, one transaction per arrival, then one that lets their rows go. An arrival whose row is still
///    there is offered again, and changes nothing: it is the applied version, a stored conflict side or held already.
/// 4. The offers from this Mac's own rows, one transaction each, whose rows stay until one of them decides it; then,
///    as in step 3, the staged branches that met no original before.
/// 5. The thaw, if a freeze has ended. Until then each pass offers again what it held back (`SyncFreeze`).
/// 6. After such a choice, one transaction that queues this Mac's own versions from the branch left again and sets the
///    mark, so that each is queued once.
/// 7. One transaction per branch, which stores the branch with the conflict it answers.
///
/// Every one of them runs under `permit`. When that ends, or the storage fails, the pass throws, and what it has not
/// reached stays staged.
struct SyncItemPass {
    /// After this many failing passes in a row a record counts as kept staged by rule, so one bad record does not
    /// keep the Mac from relying on everything else.
    static let failureLimit = 3

    struct Report {
        /// Every staged row is processed or kept by rule.
        var isProcessed = false
        /// The same, over a complete fetch.
        var isApplied = false
        /// How many of the versions offered again from this Mac's own rows failed. They have no staged row, and the
        /// next pass offers them again.
        var failedOffers = 0
        /// How many records, heads included, stay staged because the chain may still explain them, and are not set aside.
        var undecided = 0
        /// How many item records stay staged because only an update reads their format.
        var newerFormats = 0
        /// The Keychain mark does not open, so this Mac gives out no counter, and sends nothing, until an identity reset.
        var isCounterMarkRefused = false
        /// The first branch that could not be built.
        var buildFailure: (any Error)?
    }

    let vault: Vault
    let binding: Data
    let permit: SyncPermit
    let identity: any DeviceIdentity
    let counters: SyncCounterSource
    let chain: SyncChainPass
    let freeze: SyncFreeze
    /// The fetch before it staged everything.
    let isComplete: Bool
    /// The most sealed bytes it holds at once.
    let budget: Int

    /// Records Credentials to Change, and withdraws what a new departure ends, or a choice that left the branch this Mac
    /// had followed. It comes before any item: applied first, an item could replace the version that covers a hold, or one
    /// that the departed Mac could read. The row of a hold on an ended admission's version that does not open is a reason to
    /// look again: what this Mac still has of the version is held anew, so that the person can decide it.
    ///
    /// Returns the state at the fork while the branch left is not settled: only `run` settles it, once this Mac may write
    /// its own versions again, and until then every pass withdraws, which finds the same versions held. The mark follows
    /// every new tip, whatever the statement says, because it is what names the branch that this Mac followed.
    @discardableResult
    func settleDepartures() throws -> SyncChainState? {
        let state = chain.chain.state, settled = try vault.syncBinding()?.departuresSettled
        let left = settled.flatMap(SyncDigest.init(rawValue:)).flatMap { mark in
            chain.chain.branch(of: mark) == .rejected ? chain.chain.sharedState(with: mark) : nil
        }
        let isDue = try left != nil || !vault.syncUnreadableHolds(reason: .endedAdmission).isEmpty
        if isDue || (settled != state.digest.rawValue && !state.exposures.isEmpty) {
            try vault.withdrawSyncVersions(context: context(), leaving: left)
        } else if !state.exposures.isEmpty {
            try permit.checked { try vault.recordSyncExposures(state.exposures) }
        }
        if left == nil, settled != state.digest.rawValue {
            try permit.checked { try vault.saveSyncDeparturesSettled(state.digest, binding: binding) }
        }
        return left
    }

    func run() throws -> Report {
        let left = try settleDepartures()
        let context = try context()
        var stage = Stage(rows: try vault.syncStagedRows(binding: binding).filter(Self.reads), failures: try vault.syncApplyFailures())
        try offer(stage.rows, context, &stage)
        if isComplete { counters.open() }

        var offers = try vault.retrySyncNewerFormats(context: context) + vault.retrySyncCoveringMoves(context: context)
        // The loser of a name would take it from the winner that failed. One whose own row does not open claims none.
        let damaged = Set(try vault.syncUnreadableRecords().compactMap(\.itemID).map { SyncRecordName.item($0).text })
        if stage.failing.allSatisfy({ name, mayClaimName in !mayClaimName || damaged.contains(name) }) {
            offers += try vault.retrySyncCollisions(context: context)
        }
        // The original of a staged branch may be here only now: its name sorts after the branch's, or one of the offers
        // above brought it. The branch's restrictions are due in this pass.
        try offer(stage.waiting, context, &stage)
        let undecided = try setAsideUnexplained(&stage)
        // What a freeze held back has applied.
        try freeze.lift()
        let isProcessed = stage.failing.keys.allSatisfy { stage.failureCount($0) >= Self.failureLimit }
        var report = Report(isProcessed: isProcessed, isApplied: isComplete && isProcessed,
                            failedOffers: offers.count { $0 == .failed }, undecided: undecided,
                            newerFormats: stage.newer.count, isCounterMarkRefused: counters.isMarkRefused)
        guard report.isApplied, chain.allowsBuilding else { return report }
        // Before the build, so that a resolution it makes now is not written twice.
        if let left, !freeze.isFrozen {
            try permit.checked { try vault.saveSyncDeparturesSettled(chain.chain.state.digest, leaving: left, binding: binding) }
        }
        // While frozen, the build itself makes no branch.
        do {
            try vault.buildSyncConflictSides(SyncBuildContext(
                permit: permit, libraryID: chain.chain.libraryID, writerAdmission: chain.update.admission,
                epoch: chain.chain.state.newestEpoch, identity: identity, frozen: freeze.isFrozen, nextCounter: counters.next))
        } catch let ended as SyncTransportError {
            throw ended
        } catch {
            report.buildFailure = error
        }
        return report
    }

    // MARK: Staged rows

    /// What becomes of a staged row.
    private enum Fate {
        case processed
        case setAside(systemFields: Data?)
        /// It stays by rule, and is offered again in every pass.
        case kept
        /// The same, because only an update reads it.
        case newer
        /// It stays by rule too, but its original may still come in this pass.
        case awaitingOrigin
        /// It does not open, or its writer is unknown, and the chain may still explain that.
        case undecided(systemFields: Data?)
        case failed(mayClaimName: Bool)
        case deletion

        /// Receiving, step 4: the row of `item`, which had this outcome.
        init(_ outcome: SyncApplyOutcome, of item: SyncInboundItem) {
            switch outcome {
            case .staged, .restricted: self = .kept
            case .awaitingOrigin: self = .awaitingOrigin
            case .failed: self = .failed(mayClaimName: item.version.kind == .credential)
            case .setAside: self = .setAside(systemFields: item.systemFields)
            case .ignored, .wrapRefreshed, .olderWrap, .deletedHere, .held, .newer, .applied, .conflict, .closedBranch,
                 .confirmed, .collision:
                self = .processed
            }
        }
    }

    /// The rows of one pass, and what it found out about them so far.
    private struct Stage {
        let rows: [SyncStagedRow]
        /// The last row of each record.
        let last: [String: Int64]
        /// By record name, the passes in a row before this one that ended with it failing. One that is processed starts over.
        var failures: [String: Int]
        /// The records whose last copy so far failed, and whether it may claim a name. A pass counts once, however many
        /// copies fail in it.
        var failing: [String: Bool] = [:]
        /// By record name, the copy of a branch that waits for its original. A later copy that decides nothing leaves it.
        var awaitingOrigin: [String: Int64] = [:]
        /// The records with a copy that the chain may still explain, each with the last one, or that only an update reads. A
        /// later copy that is decided takes the record out.
        var undecided: [String: (sequence: Int64, systemFields: Data?)] = [:], newer = Set<String>()

        init(rows: [SyncStagedRow], failures: [String: Int]) {
            (self.rows, self.failures) = (rows, failures)
            last = Dictionary(rows.map { ($0.name, $0.sequence) }, uniquingKeysWith: max)
        }

        /// The branches that wait for their originals, each with its later copies, which follow it again.
        var waiting: [SyncStagedRow] { rows.filter { row in awaitingOrigin[row.name].map { row.sequence >= $0 } == true } }

        func failureCount(_ name: String) -> Int { failures[name, default: 0] + 1 }
    }

    /// The rows that are its own: items, and names of no kind. The chain pass reads statements and the tip, and the head
    /// pass the heads. The chain pass and `readRecoveryEnvelopes` read the recovery envelopes, which hold nothing back.
    private static func reads(_ row: SyncStagedRow) -> Bool {
        switch SyncRecordName(text: row.name) {
        case .item?: true
        case .head?, .statement?, .recoveryEnvelope?, .tip?: false
        case nil: !row.name.hasPrefix("s_")
        }
    }

    private func offer(_ rows: [SyncStagedRow], _ context: SyncApplyContext, _ stage: inout Stage) throws {
        for batch in SyncStagedRow.batches(rows, limit: budget) { try offer(batch: batch, context, &stage) }
    }

    private func offer(batch: [SyncStagedRow], _ context: SyncApplyContext, _ stage: inout Stage) throws {
        var settlement = SyncStageSettlement()
        var fates = [Fate?](), items = [SyncInboundItem]()
        for row in batch {
            try autoreleasepool {
                switch try read(row, countingIn: &settlement.ownCounter) {
                case .item(let item):
                    items.append(item)
                    fates.append(nil)
                case .fate(let fate): fates.append(fate)
                }
            }
        }
        var outcomes = zip(items, items.isEmpty ? [] : try vault.applySyncItems(items, context: context)).makeIterator()
        items = []
        for (row, fate) in zip(batch, fates) {
            let decided = fate ?? outcomes.next().map { item, outcome in Fate(outcome, of: item) }
            settle(row, decided ?? .failed(mayClaimName: true), in: &settlement, &stage)
        }
        try permit.checked { try vault.settleSyncStage(settlement, binding: binding) }
    }

    private enum Reading {
        case item(SyncInboundItem)
        case fate(Fate)
    }

    /// Opens one row. Only an item whose writer the chain names, or ends without naming, is offered.
    private func read(_ row: SyncStagedRow, countingIn seen: inout UInt64) throws -> Reading {
        let staged: SyncFetchedRecord?
        do {
            staged = try vault.syncStagedRecord(row, binding: binding).record
        } catch SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue) {
            return .fate(.failed(mayClaimName: true))
        }
        guard let record = staged else { return .fate(.deletion) }
        let isCurrent = chain.isCurrent(afterCompleteFetch: isComplete, for: record.epoch), version: SyncItemVersion, epoch: UInt32
        switch record.item(on: chain.chain, epochKeys: chain.keyring.epochKeys) {
        case .version(let opened, let wrapEpoch): (version, epoch) = (opened, wrapEpoch)
        case .newer: return .fate(.newer)
        case .malformed: return .fate(.setAside(systemFields: record.systemFields))
        case .unopened:
            return .fate(isCurrent ? .setAside(systemFields: record.systemFields) : .undecided(systemFields: record.systemFields))
        }
        seen = max(seen, SyncCounterSource.floor(version.vector.counter(for: counters.device)))
        guard isCurrent || chain.chain.state.admission(version.writerAdmission) != nil else {
            return .fate(.undecided(systemFields: record.systemFields))
        }
        return .item(SyncInboundItem(version: version, wrapEpoch: epoch, systemFields: record.systemFields))
    }

    /// Notes `fate` for the batch's settlement. The rows of a record come in fetch order, so a later copy that is
    /// decided takes the place of what an earlier one left.
    private func settle(_ row: SyncStagedRow, _ fate: Fate, in settlement: inout SyncStageSettlement, _ stage: inout Stage) {
        func decided(through sequence: Int64, _ marker: SyncSetAsideRecord? = nil) {
            settlement.settled[row.name] = sequence
            settlement.setAside[row.name] = marker
            stage.awaitingOrigin[row.name] = nil
            stage.undecided[row.name] = nil
            stage.newer.remove(row.name)
            if stage.failing.removeValue(forKey: row.name) != nil || stage.failures[row.name] != nil { settlement.failures[row.name] = 0 }
            // A copy that stays does not end what a later one of the same record keeps failing at.
            if sequence == row.sequence { stage.failures[row.name] = nil }
        }
        switch fate {
        case .processed: decided(through: row.sequence)
        case .setAside(let fields): decided(through: row.sequence, SyncSetAsideRecord(recordName: row.name, systemFields: fields))
        case .kept: decided(through: row.sequence - 1)
        case .newer:
            decided(through: row.sequence - 1)
            stage.newer.insert(row.name)
        case .awaitingOrigin:
            decided(through: row.sequence - 1)
            stage.awaitingOrigin[row.name] = row.sequence
        case .undecided(let fields): stage.undecided[row.name] = (row.sequence, fields)
        case .failed(let mayClaimName):
            stage.failing[row.name] = mayClaimName
            let count = stage.failureCount(row.name)
            settlement.failures[row.name] = count
            // Kept by rule from now on, so its earlier rows go as well.
            if count >= Self.failureLimit {
                settlement.settled[row.name] = row.sequence - 1
                stage.awaitingOrigin[row.name] = nil
            }
        case .deletion:
            settlement.deletions.append(row)
            // A later copy says that the server has the record again.
            if stage.last[row.name] == row.sequence, case .item(let id)? = SyncRecordName(text: row.name) { settlement.missing.append(id) }
        }
    }

    /// Once the chain is read to its end, nothing that this Mac can expect explains a record that is still undecided, such as
    /// one that a removed Mac saved under an epoch the chain never had. It is set aside, so that the notice counts it and
    /// Ignore… reaches it, and stays staged, because its statement may come after all: then it applies, and that takes the
    /// marker away. The row of one that the person has ignored goes, and a send may save over the record. Another copy has
    /// other system fields, and needs Ignore… again. What an earlier copy failed at ends with the rows, since nothing offers
    /// it again. A frozen Mac expects more of the chain, or a choice.
    ///
    /// Returns how many the chain may still explain.
    private func setAsideUnexplained(_ stage: inout Stage) throws -> Int {
        guard !stage.undecided.isEmpty, !freeze.isFrozen, chain.isReadToItsEnd(afterCompleteFetch: isComplete) else {
            return stage.undecided.count
        }
        let markers = Dictionary(try vault.syncSetAsideRecords().map { ($0.recordName, $0) }) { first, _ in first }
        var settlement = SyncStageSettlement()
        for (name, copy) in stage.undecided {
            let marker = markers[name].flatMap { $0.systemFields == copy.systemFields ? $0 : nil }
            if marker?.ignored == true {
                settlement.settled[name] = copy.sequence
                settlement.failures[name] = 0
                stage.failing[name] = nil
            } else if marker == nil {
                settlement.setAside[name] = SyncSetAsideRecord(recordName: name, systemFields: copy.systemFields)
            }
        }
        try permit.checked { try vault.settleSyncStage(settlement, binding: binding) }
        return 0
    }

    private func context() throws -> SyncApplyContext {
        let state = chain.chain.state
        return SyncApplyContext(permit: permit,
                                eligibility: SyncEligibility(state: state, finalHeads: try SyncHeadPass.finalHeads(state, in: vault),
                                                             departureExclusions: try vault.syncHeldDigests()),
                                frozen: freeze.isFrozen, ownDevice: counters.device)
    }
}
