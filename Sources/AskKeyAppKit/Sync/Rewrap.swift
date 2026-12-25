import AskKeyDevices
import AskKeyVault
import Foundation

/// Rewraps (credential-sync spec → Sending → Rewraps): after a new epoch every record is saved again under it, or whoever
/// has the key of an earlier one could still read it, and no Mac could ever retire that one. What is due follows from
/// `sync_records` and the chain, so nothing remembers it: a stop between two records loses nothing, and another new epoch
/// only moves the target. They go through the send cycle like repairs (`Repair.swift`), after this Mac's own changes of
/// their class. Unlike a repair, one that did not get through is tried again like a change of this Mac's, because each is
/// saved over exactly the record that it rewraps.
extension SyncChainPass {
    /// Which records this Mac rewraps. The one whose statement brought the newest epoch does all that it has. The others do
    /// what that one's head lacks, once they have read one of its heads under that epoch; one about a branch that this Mac
    /// does not follow is none. If that Mac goes, the statement that says so brings another epoch. What a choice at a fork
    /// has marked is not asked about here (`SyncTables.leaveEpochs`).
    func rewraps(in vault: Vault) throws -> SyncRewraps {
        guard let rotator = chain.path.last(where: { $0.body.newEpoch != nil })?.signer else { return .none }
        guard rotator != update.admission else { return .all }
        guard try shownEpochs(in: vault)[rotator] == chain.state.newestEpoch,
              let head = try vault.syncHeads(of: [rotator]).first else { return .none }
        return .besides(Dictionary(head.versions.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    // MARK: Status

    func membersBehind(in vault: Vault) throws -> Set<SyncDigest> {
        let newest = chain.state.newestEpoch
        return try Set(chain.state.members.map(\.digest)).subtracting(shownEpochs(in: vault).filter { $0.value == newest }.keys)
    }

    func olderEpochCount(in vault: Vault) throws -> Int { try vault.syncItemsNotWrapped(under: chain.state.newestEpoch).count }
}
