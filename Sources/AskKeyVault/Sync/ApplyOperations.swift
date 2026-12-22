import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// The Vault's apply core (credential-sync spec → Receiving, steps 4 to 7 for items): the
/// receiver hands it opened item records and the chain view, and it decides each one against
/// this Mac's rows. Nothing here sends, publishes or creates an approval or an allowance; the
/// sync apply path records no local change, so nothing it writes echoes back.
extension Vault {
    /// Applies `items`, one fetch's arrivals. Each arrival is verified (its writer's admission,
    /// pair and epochs, by the chain view) and its content validated outside any lock; a record
    /// that fails is set aside and writes nothing. Name ownership is then decided across the
    /// whole batch before any row is inserted (`NamesPlan.swift`). Each remaining arrival runs
    /// under one background exclusive change of the access gate and in one SQLite transaction,
    /// which classifies it against `sync_records` and `sync_held` and applies the restrictions,
    /// the version rule with the permission table, the fallback, the wrapping rule and
    /// `sync_events`; a rename cycle runs as one. Arrivals run in batch order, except that a
    /// rename runs after the rename that frees its name. Decoded content and encrypted rows are in
    /// memory for one step at a time. Every credential whose row changed is revalidated as a local
    /// change is. Returns one outcome per item, in the given order: a step whose own transaction
    /// throws is `failed` and the others go on; only what concerns every item (no key, no sync
    /// storage, the gate) throws.
    @discardableResult
    package func applySyncItems(_ items: [SyncInboundItem], context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        let key = try requireKey()
        guard try isSyncStorageAvailable else { throw SyncStorageError.unavailable }
        let (plan, verdicts) = try syncNamePlan(items, context: context, key: key)
        var outcomes = [SyncApplyOutcome](repeating: .setAside, count: items.count)
        var reoffer: [SyncInboundItem] = []
        func prepared(_ position: Int) -> SyncPreparedArrival? {
            var arrival = verdicts[position].flatMap { prepareSyncArrival(items[position], verdict: $0, key: key) }
            arrival?.lostName = plan.lost.contains(position)
            return arrival
        }
        func applyAlone(_ position: Int) throws {
            guard let arrival = prepared(position) else { return }
            let step = try isolatedSyncStep(context: context) { store, db, environment in
                try store.applySyncArrival(db, arrival, environment: environment)
            }
            outcomes[position] = step?.outcomes[0] ?? .failed
            reoffer += step?.reoffer ?? []
        }
        for step in plan.steps(count: items.count) {
            try autoreleasepool {
                switch step {
                case .one(let position): try applyAlone(position)
                case .cycle(let positions):
                    guard let cycle = try applySyncRenameCycle(positions.map(prepared), context: context) else {
                        return try positions.forEach(applyAlone)
                    }
                    for (position, outcome) in zip(positions, cycle) { outcomes[position] = outcome }
                }
            }
        }
        // An original whose own branch a cleanup closed meets its conflicting versions again, so one that
        // now dominates this Mac's side applies; they were processed before, so only their effect counts, and
        // a re-offer that throws leaves them open as conflicts without losing the outcomes above.
        var local = context
        local.isLocalReoffer = true
        if !reoffer.isEmpty { _ = try? applySyncItems(reoffer, context: local) }
        return outcomes
    }

    /// Every version held from an ended admission, for `SyncEligibility`'s exclusions.
    package func syncHeldDigests() throws -> Set<SyncDigest> {
        try store.readSyncTables { try $0.heldDigests() }
    }

    /// Step 4.2: the verdict, which sets aside a record whose writer does not resolve, whose
    /// pair does not verify or whose `firstEpoch` lies outside its writer's range or above
    /// the wrap epoch; nil for one set aside.
    func syncVerdict(_ item: SyncInboundItem, eligibility: SyncEligibility) -> SyncEligibility.Verdict? {
        let verdict = eligibility.verdict(for: item.version, wrapEpoch: item.wrapEpoch)
        if case .setAside = verdict { return nil }
        return verdict
    }

    /// Step 4.2, after the verdict: the content, validated as creation is unless its format is
    /// newer; nil sets the record aside.
    func prepareSyncArrival(_ item: SyncInboundItem, verdict: SyncEligibility.Verdict,
                            key: SymmetricKey) -> SyncPreparedArrival? {
        guard let content = try? SyncItemContent(item.version) else { return nil }
        var record: CredentialRecord?
        if case .credential(let credential) = content {
            guard let prepared = try? syncAppliedRecord(credential, key: key) else { return nil }
            record = prepared
        }
        return SyncPreparedArrival(item: item, verdict: verdict, content: content, record: record)
    }

    /// One step under the background exclusive change: an agent operation that starts
    /// meanwhile waits for it instead of failing, and a pause stays a pause. Use Allow from
    /// other Macs is read for each step inside the change and before the transaction, in the
    /// order turning it off takes (the read takes the device lock), so an arrival after the
    /// person turns it off never applies a remote Allow; only a value that reads on is on.
    /// Every credential whose row changed then ends its pending requests and approvals, leaves
    /// timed allowances and prepared runs, and has its delivered files revoked, and the catalog
    /// changes.
    func applySyncStep(context: SyncApplyContext,
                       _ body: (VaultStore, Database, SyncApplyEnvironment) throws -> SyncApplyStep) throws
        -> SyncApplyStep {
        try syncStepResult(context: context, body).get()
    }

    /// `applySyncStep` for one arrival or cycle of a batch: nil when its own transaction threw and so
    /// wrote nothing. A closed store or a schema that is not current concerns every item and throws.
    func isolatedSyncStep(context: SyncApplyContext,
                          _ body: (VaultStore, Database, SyncApplyEnvironment) throws -> SyncApplyStep) throws
        -> SyncApplyStep? {
        switch try syncStepResult(context: context, body) {
        case .success(let step): return step
        case .failure(let error):
            if Self.concernsEverySyncItem(error) { throw error }
            return nil
        }
    }

    static func concernsEverySyncItem(_ error: Error) -> Bool {
        if case .unavailable? = error as? SyncStorageError { return true }
        if case .vaultLocked? = error as? VaultError { return true }
        return false
    }

    /// The step's transaction as a result, so its error is told from one before it (the gate, the
    /// store, an ended permit), which throws. The permit is checked inside the exclusive change: a local
    /// change can hold that one while it waits for the gate lock, which `checked` holds, so the other order
    /// could deadlock.
    private func syncStepResult(context: SyncApplyContext,
                                _ body: (VaultStore, Database, SyncApplyEnvironment) throws -> SyncApplyStep) throws
        -> Result<SyncApplyStep, Error> {
        let deliveryManager = try fileDeliveryManager.get()
        let store = try store
        let wasPaused = try agentAccessGate.beginExclusiveChange(.background)
        var changed = Set<String>()
        var groupsChanged = false
        defer {
            for id in changed.sorted() {
                brokerRequests.cancelPending(credentialID: id)
                approvalRequests.cancelPending(credentialID: id)
                deliveryManager.revoke(credentialID: id)
            }
            finishCredentialChange(wasPaused: wasPaused, snapshotChanged: !changed.isEmpty || groupsChanged)
        }
        let allowRemote = (try? syncAllowRemote(libraryID: context.eligibility.state.libraryID)) == .on
        var environment = SyncApplyEnvironment(eligibility: context.eligibility, allowRemote: allowRemote,
                                               frozen: context.frozen, now: currentDate, ownDevice: context.ownDevice)
        environment.isLocalReoffer = context.isLocalReoffer
        let result = try context.permit.checked {
            Result { try store.db.write { db in try body(store, db, environment) } }
        }
        if case .success(let step) = result {
            changed = step.changed
            groupsChanged = step.groupsChanged
        }
        return result
    }
}
