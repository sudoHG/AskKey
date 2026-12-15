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
    /// rename runs after the rename that frees its name. Every credential whose row changed is
    /// revalidated as a local change is. Returns one outcome per item, in the given order.
    @discardableResult
    package func applySyncItems(_ items: [SyncInboundItem], context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        let key = try requireKey()
        guard try isSyncStorageAvailable else { throw SyncStorageError.unavailable }
        var arrivals = items.map { prepareSyncArrival($0, eligibility: context.eligibility, key: key) }
        let plan = try syncNamePlan(arrivals, context: context)
        for position in plan.lost { arrivals[position]?.lostName = true }
        var outcomes = [SyncApplyOutcome](repeating: .setAside, count: items.count)
        var reoffer: [SyncInboundItem] = []
        for step in plan.steps(count: items.count) {
            switch step {
            case .one(let position):
                guard let arrival = arrivals[position] else { continue }
                let applied = try applySyncStep(context: context) { store, db, environment in
                    try store.applySyncArrival(db, arrival, environment: environment)
                }
                outcomes[position] = applied.outcomes[0]
                reoffer += applied.reoffer
            case .cycle(let positions):
                for (position, outcome) in zip(positions, try applySyncRenameCycle(positions.compactMap { arrivals[$0] },
                                                                                   context: context)) {
                    outcomes[position] = outcome
                }
            }
        }
        // An original whose own branch a cleanup closed meets its conflicting versions again, so one that
        // now dominates this Mac's side applies; they were processed before, so only their effect counts.
        var local = context
        local.isLocalReoffer = true
        if !reoffer.isEmpty { _ = try applySyncItems(reoffer, context: local) }
        return outcomes
    }

    /// Every version held from an ended admission, for `SyncEligibility`'s exclusions.
    package func syncHeldDigests() throws -> Set<SyncDigest> {
        try store.readSyncTables { try $0.heldDigests() }
    }

    /// Step 4.2: the verdict, which sets aside a record whose writer does not resolve, whose
    /// pair does not verify or whose `firstEpoch` lies outside its writer's range or above
    /// the wrap epoch; then the content, validated as creation is unless its format is newer.
    private func prepareSyncArrival(_ item: SyncInboundItem, eligibility: SyncEligibility,
                                    key: SymmetricKey) -> SyncPreparedArrival? {
        let verdict = eligibility.verdict(for: item.version, wrapEpoch: item.wrapEpoch)
        if case .setAside = verdict { return nil }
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
        let step = try store.db.write { db in try body(store, db, environment) }
        changed = step.changed
        groupsChanged = step.groupsChanged
        return step
    }
}
