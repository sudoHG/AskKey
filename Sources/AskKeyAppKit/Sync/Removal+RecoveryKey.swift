import AskKeyDevices
import AskKeyVault
import Foundation

/// The Remove that replaces the recovery key (credential-sync spec → Removal, leaving, erase and reset; Recovery key,
/// rotation and restore). It is signed with the approval keys, so unlike any other it ends with its flow
/// (`SyncRecoveryKeyFlow`), and what is stored of it is not sent any more.
extension SyncRecoveryKeyChange {
    /// Replaces the key that `statement` had set, which the person saw, as `target` is removed.
    static func replace(_ statement: SyncDigest, removing target: SyncDigest, exposure: SyncStatement.Exposure, in vault: Vault,
                        onConsent: @escaping @MainActor @Sendable (_ binding: Data) throws -> Void,
                        onEnd: @escaping @MainActor @Sendable (_ noLongerApplies: Bool) -> Void) -> Self {
        Self(action: .removeSyncMac,
             kind: .setting(operation: { .remove(target, exposure, replacingRecoveryKeyWith: $0) }, draft: { pass, key in
                 guard pass.isSet(statement, andNotBy: target) else { return nil }
                 return try pass.draft(for: .remove(target, exposure: exposure, recoveryKey: .replace(key)), in: vault)
             }),
             check: { try await $0.checkReplacing(statement, removing: target) },
             onConsent: onConsent, onEnd: onEnd)
    }
}

extension SyncChainPass {
    /// The admission of another member, unless something else comes before its Remove.
    func removable(_ target: SyncDigest) throws(SyncRemovalObstacle) -> SyncAdmission {
        if chain.hasOpenFork { throw .forkOpen }
        if needsNewerVersion { throw .needsNewerVersion }
        guard target != update.admission, let mac = chain.state.admission(target), mac.isCurrent else { throw .notMember }
        return mac
    }

    /// The key of this statement still stands, and does not go with the Mac that is removed.
    fileprivate func isSet(_ statement: SyncDigest, andNotBy target: SyncDigest) -> Bool {
        chain.state.recoveryKey.map { $0.statement == statement && $0.setter != target } == true
    }
}

private extension SyncCoordinator {
    /// Throws why the Remove may not go now, or that it is not this one any more: its target has gone, or another key is set.
    func checkReplacing(_ statement: SyncDigest, removing target: SyncDigest) throws {
        guard let pass = try known else { return }
        guard pass.update.ended == nil else { throw SyncCoordinatorError.changeNoLongerApplies }
        do { _ = try pass.removable(target) } catch .notMember { throw SyncCoordinatorError.changeNoLongerApplies }
        guard pass.isSet(statement, andNotBy: target) else { throw SyncCoordinatorError.changeNoLongerApplies }
    }
}
