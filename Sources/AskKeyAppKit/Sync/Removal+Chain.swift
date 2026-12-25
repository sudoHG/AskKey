import AskKeyDevices
import AskKeyVault
import Foundation

/// What the person chose for one Remove. Every try derives the statement from it anew.
struct SyncRemovalOrder: Equatable, Sendable {
    /// What becomes of the recovery key, where the chain leaves a choice.
    enum KeyChoice: Equatable, Sendable {
        case keep, clear
        /// A statement that was stored at this position clears the key: the person chose that, or the chain demanded it. It
        /// is about the key that stood then, so one set since stays.
        case clearSet(before: UInt32)
    }

    let target: SyncDigest
    let exposure: SyncStatement.Exposure
    var recoveryKey = KeyChoice.keep
}

/// The permit ended, or the coordinator stopped, before the Remove was on the chain or had failed. It goes on.
struct SyncRemovalInterrupted: Error, Equatable {}

/// The Remove (credential-sync spec → Membership statements → Appending; Removal, leaving, erase and reset). It needs no
/// approval signature, so a stored one can go on without the person: after a relaunch, and when the chain has moved. What
/// ends it is that its target is no member on the followed path any more, or a failure that the person is told of. The
/// stored statement says which: only one that is not given up is ever sent.
extension SyncCoordinator {
    func remove(_ order: SyncRemovalOrder) async throws {
        makeRoom(for: .statement, readsItself: true)
        try await serialized { (turn: borrowing Turn) in try await self.remove(order, turn) }
    }

    /// The same as a step of an operation that has the turn. It throws `SyncRemovalInterrupted` while it may still go on, and
    /// anything else once nothing sends it any more.
    func remove(_ order: SyncRemovalOrder, _ turn: borrowing Turn) async throws {
        do {
            // This one's statement would take the place of another one that was interrupted.
            if try interruptedRemoval()?.target != order.target { await resumeRemoval(turn) }
            try await send(turn, nil)
            var isRotated = false
            while pass?.chain.state.isMember(order.target) != false {
                do {
                    try await appendNext(turn) { try $0.draft(for: order, in: self.vault) }
                } catch SyncChainViolation.leavePending {
                    // The person waits, so its Rotate waits for nothing that the leaver's last head names.
                    try await rotateForLeaves(turn)
                    isRotated = true
                }
            }
            // Another member was faster, and nothing else would let go of this one's.
            if let stored = try storedAppend?.statement, stored.removes(order.target) { try drop(turn) }
            if isRotated { applyStaged(turn) }
        } catch {
            // Whatever the call says: another member may have removed it too, or an answer was lost.
            if pass?.chain.state.isMember(order.target) == false { return }
            do {
                try turn.checked {
                    guard let stored = try storedAppend?.statement, stored.removes(order.target) else { return }
                    try vault.giveUpSyncAppend(binding: bindingID)
                }
            } catch { throw SyncRemovalInterrupted() }
            throw error
        }
    }

    /// Appends the Rotate that pending Leaves wait for, at once. Another member's may be there already.
    func rotateForLeaves(_ turn: borrowing Turn) async throws {
        do {
            try await appendNext(turn) { $0.chain.state.pendingLeaves.isEmpty ? nil : try $0.draft(for: .rotate, in: self.vault) }
        } catch SyncCoordinatorError.changeNoLongerApplies where pass?.update.ended == nil {}
    }

    /// The stored Remove of which nobody was told that it failed. One that replaces the recovery key ends with its flow.
    func interruptedRemoval() throws -> SyncRemovalOrder? {
        guard let (stored, isGivenUp) = try storedAppend, !isGivenUp,
              case .remove(let target, let exposure, _, _, let change) = stored.body else { return nil }
        switch change {
        case .keep: return SyncRemovalOrder(target: target, exposure: exposure)
        case .clear: return SyncRemovalOrder(target: target, exposure: exposure, recoveryKey: .clearSet(before: stored.position))
        case .replace: return nil
        }
    }

    /// Goes on with what a quit, a crash or a closed gate interrupted: after a complete read, and before anything else is
    /// appended. A failure is told by its own flow (`takeFailedRemoval`), and not by the caller, whom it does not stop.
    func resumeRemoval(_ turn: borrowing Turn) async {
        guard let order = try? interruptedRemoval() else { return }
        do { try await remove(order, turn) } catch is SyncRemovalInterrupted {} catch { failedRemoval = (order.target, error) }
    }

    /// Hands over the failure of one that was gone on with here, once.
    func takeFailedRemoval() -> (target: SyncDigest, error: any Error)? {
        defer { failedRemoval = nil }
        return failedRemoval
    }
}

extension SyncStatement {
    func removes(_ target: SyncDigest) -> Bool {
        if case .remove(target, _, _, _, _) = body { true } else { false }
    }
}

/// Whether the one member that a departure leaves behind has a recovery key. Without one, a backup file is its only way back.
enum SyncLastMember: Equatable, Sendable {
    case withRecoveryKey, withoutRecoveryKey
}

extension SyncChainPass {
    /// Nil when the target is no other member any more.
    func draft(for order: SyncRemovalOrder, in vault: Vault) throws -> SyncChainDraft? {
        try draft(for: .remove(order.target, exposure: order.exposure, recoveryKey: keyChange(for: order)), in: vault)
    }

    /// What the chain demands now, and otherwise what the person chose, so that a Remove never fails over the key.
    private func keyChange(for order: SyncRemovalOrder) -> SyncRotation.RecoveryKey {
        guard let key = chain.state.recoveryKey else { return .keep }
        if key.setter == order.target { return .clear }
        switch order.recoveryKey {
        case .keep: return .keep
        case .clear: return .clear
        case .clearSet(let position):
            return chain.path.contains { $0.digest == key.statement && $0.position < position } ? .clear : .keep
        }
    }

    /// Nil unless exactly one member stays once `departing` has gone. Its key goes with the Mac that set it, also with one
    /// whose Leave still waits for its Rotate.
    func lastMember(after departing: SyncDigest, clearsKey: Bool = false) -> SyncLastMember? {
        let state = chain.state
        guard state.members.count(where: { $0.digest != departing }) == 1 else { return nil }
        guard !clearsKey, let setter = state.recoveryKey?.setter, setter != departing, state.isMember(setter) else { return .withoutRecoveryKey }
        return .withRecoveryKey
    }
}
