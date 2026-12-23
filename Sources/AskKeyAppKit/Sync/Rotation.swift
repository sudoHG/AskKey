import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// The Rotates that this Mac appends by itself (credential-sync spec → Freeze and branch choice). That one is due follows
/// from the chain alone, so nothing has to remember it across a restart, and another member's does as well.
extension SyncChainPass {
    /// The members of a branch not chosen hold the epoch that the chosen one had at the fork, so a new one comes first
    /// before this Mac sends content: a Rotate, or a Remove, above the last fork. A Mac that was added above a fork has
    /// chosen there too.
    var owesRotation: Bool {
        guard !chain.hasOpenFork, let fork = chain.forks.last else { return false }
        return !chain.path.drop { $0.digest != fork.predecessor }.dropFirst().contains { $0.body.newEpoch != nil }
    }

    /// Empty: it lists no Leave, and changes no recovery key. While a Leave is pending, only the Rotate that lists it is
    /// valid, and does as well. While a head speaks against the chain it waits: this Mac may have been removed, and its
    /// statement would make a fork. Without every key, the others would have to do without some epoch as well.
    fileprivate var rotationAfterChoice: SyncChainDraft? {
        guard owesRotation, evidence.isEmpty, missingEnvelopes.isEmpty, chain.state.pendingLeaves.isEmpty,
              chain.state.newestEpoch < .max else { return nil }
        let epoch = chain.state.newestEpoch + 1
        var keys = keyring.epochKeys
        keys[epoch] = SymmetricKey(size: .bits256)
        return SyncChainDraft(body: .rotate(leaves: [], newEpoch: epoch, departed: [], recoveryKey: .keep), epochKeys: keys)
    }
}

extension SyncCoordinator {
    /// Appends the Rotate that a choice owes, and applies what waited for it. Only after a complete fetch, so that a choice
    /// made without a connection does not wait for one, and not while the Mac is frozen. A Mac that is still joining writes
    /// nothing.
    func rotateIfDue(_ permit: SyncPermit) async throws {
        guard isComplete, !isFrozen, let pass, !pass.needsNewerVersion, pass.rotationAfterChoice != nil,
              try vault.syncBinding()?.isMember == true else { return }
        do {
            try await append(permit) { $0.rotationAfterChoice }
        } catch SyncCoordinatorError.changeNoLongerApplies, SyncCoordinatorError.needsNewerVersion {
            // What the append read first says so: another member's Rotate, say, or a head that shows more.
            return
        }
        applyStaged(permit)
    }
}
