import AskKeyDevices
import AskKeyVault
import Foundation

/// What one item pass does about the freeze (credential-sync spec → Freeze and branch choice). The binding keeps the
/// freeze with its reason, and each pass judges it again from the chain and the heads, so one that stops anywhere is made
/// good by the next. Both changes are one commit each, which holds the binding and every bound row:
///
/// 1. `begin`, before the heads, the departures and the items of a frozen pass. A stop before it leaves nothing that came
///    with the reason applied.
/// 2. `lift`, once the items that the freeze held back have applied. Up to then their credentials, new ones too, keep the
///    `freeze` reason, so a stop before it leaves every Allow asking.
struct SyncFreeze {
    let vault: Vault
    let permit: SyncPermit
    /// Nil while content flows.
    let reason: SyncFreezeReason?
    /// What the binding says.
    let stored: SyncFreezeReason?

    var isFrozen: Bool { reason != nil }

    /// `isComplete`: the fetch before the pass staged everything.
    init(vault: Vault, permit: SyncPermit, chain: SyncChainPass, isComplete: Bool) throws {
        (self.vault, self.permit, stored) = (vault, permit, try vault.syncBinding()?.freeze)
        reason = Self.reason(chain, isComplete: isComplete, stored: stored)
    }

    /// A head that is ahead, or does not open, says that the server has more than this Mac does. That is evidence once a
    /// complete fetch has not brought it. It starts no freeze over a statement that only an update reads, which explains
    /// it. A freeze that it started goes on while it stands, whatever such a statement or an incomplete fetch leaves open.
    private static func reason(_ pass: SyncChainPass, isComplete: Bool, stored: SyncFreezeReason?) -> SyncFreezeReason? {
        let evidence = Set(pass.evidence.values)
        if pass.chain.hasOpenFork { return .fork }
        if evidence.contains(.differs) { return .differs }
        if !evidence.isEmpty, stored == .ahead || stored == .unopened || (isComplete && !pass.needsNewerVersion) {
            return evidence.contains(.ahead) ? .ahead : .unopened
        }
        // The choice alone ends a fork. Any other freeze ends after a complete fetch, and not while the head that caused it
        // may be one that can no longer be read, which takes nothing back. Its member's next one decides.
        return stored == .fork || (isComplete && pass.unreadableHeads.isEmpty) ? nil : stored
    }

    func begin() throws {
        if let reason { try vault.setSyncFreeze(reason, under: permit) }
    }

    func lift() throws {
        if reason == nil, stored != nil { try vault.setSyncFreeze(nil, under: permit) }
    }
}

extension SyncCoordinator {
    /// Content is held back in both directions, as the last pass stored it. Without an answer it is.
    var isFrozen: Bool {
        do { return try vault.syncBinding()?.freeze != nil } catch { return true }
    }

    /// Reads by name what the fetch did not give this Mac to read, and follows the chain with what the server has: the
    /// staged statements whose rows do not open, and the stored append, which is only settled here and never sent. Without
    /// it, the head of a member that has followed the append would freeze this Mac over its own statement. Returns why it
    /// could not: then the rows stay, and the read counts as incomplete. A statement that the server does not have leaves
    /// nothing to wait for.
    func readAgain(_ permit: SyncPermit, admission: SyncDigest) async throws -> (any Error)? {
        guard let pass, pass.update.ended == nil else { return nil }
        let damaged = pass.damaged, names = Set(damaged.map(\.name) + [pass.unsettledAppend?.recordName.text].compactMap { $0 })
        guard !names.isEmpty else { return nil }
        let records: [SyncRecordName: SyncFetchedRecord]
        do {
            records = try await fetch(names.sorted().compactMap(SyncRecordName.init(text:)), permit)
            try permit.checked { try vault.replaceSyncStage(damaged, with: Array(records.values), binding: bindingID) }
        } catch { return error }
        try follow(permit, admission: admission)
        try dropOvertakenRotate(permit, answered: records)
        return nil
    }
}
