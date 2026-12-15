import AskKeyDevices
import CryptoKit
import Foundation

/// The Vault's apply core (credential-sync spec → Receiving, steps 4 and 6 for items): the
/// receiver hands it opened item records and the chain view, and it decides each one against
/// this Mac's rows. Nothing here sends, publishes or creates an approval or an allowance; the
/// sync apply path records no local change, so nothing it writes echoes back.
extension Vault {
    /// Applies `items` in order. Each arrival is verified (its writer's admission, pair and
    /// epochs, by the chain view) and its content validated outside any lock; a record that
    /// fails is set aside and writes nothing. Each remaining arrival then runs under one
    /// background exclusive change of the access gate and in one SQLite transaction, which
    /// classifies it against `sync_records` and `sync_held` and applies the restrictions, the
    /// version rule with the permission table, the fallback, the wrapping rule and
    /// `sync_events`. Every credential whose row changed is revalidated as a local change is.
    @discardableResult
    package func applySyncItems(_ items: [SyncInboundItem], context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        let key = try requireKey()
        guard try isSyncStorageAvailable else { throw SyncStorageError.unavailable }
        var outcomes: [SyncApplyOutcome] = []
        for item in items {
            guard let arrival = prepareSyncArrival(item, eligibility: context.eligibility, key: key) else {
                outcomes.append(.setAside)
                continue
            }
            outcomes.append(try applySyncArrival(arrival, context: context))
        }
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

    /// One arrival under the background exclusive change: an agent operation that starts
    /// meanwhile waits for it instead of failing, and a pause stays a pause. Use Allow from
    /// other Macs is read for each arrival inside the change and before the transaction, in the
    /// order turning it off takes (the read takes the device lock), so an arrival after the
    /// person turns it off never applies a remote Allow; only a value that reads on is on.
    /// Every credential whose row changed then ends its pending requests and approvals, leaves
    /// timed allowances and prepared runs, and has its delivered files revoked, and the catalog
    /// changes.
    private func applySyncArrival(_ arrival: SyncPreparedArrival,
                                  context: SyncApplyContext) throws -> SyncApplyOutcome {
        let deliveryManager = try fileDeliveryManager.get()
        let store = try store
        let wasPaused = try agentAccessGate.beginExclusiveChange(.background)
        var changed = Set<String>()
        defer {
            for id in changed.sorted() {
                brokerRequests.cancelPending(credentialID: id)
                approvalRequests.cancelPending(credentialID: id)
                deliveryManager.revoke(credentialID: id)
            }
            finishCredentialChange(wasPaused: wasPaused, snapshotChanged: !changed.isEmpty)
        }
        let allowRemote = (try? syncAllowRemote(libraryID: context.eligibility.state.libraryID)) == .on
        let environment = SyncApplyEnvironment(eligibility: context.eligibility, allowRemote: allowRemote,
                                               frozen: context.frozen, now: currentDate)
        let step = try store.db.write { db in try store.applySyncArrival(db, arrival, environment: environment) }
        changed = step.changed
        return step.outcome
    }
}
