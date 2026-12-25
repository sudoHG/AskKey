import AskKeyDevices
import AskKeyVault
import Foundation

/// A fork that this Mac has not decided, as the chooser shows it (credential-sync spec → Freeze and branch choice).
package struct SyncOpenFork: Equatable, Sendable {
    /// The last statement that the branches share.
    let predecessor: SyncDigest
    let branches: [SyncForkBranch]
}

/// What the library is on one side of a fork, up to the last statement this Mac has of it, or to the next fork there.
struct SyncForkBranch: Equatable, Sendable {
    struct RecoveryKeyChange: Equatable, Sendable {
        enum Kind: Sendable { case set, replaced, removed }
        let kind: Kind
        /// The admission that signed it.
        let signer: SyncDigest
    }

    /// The statement that the choice names.
    let child: SyncDigest
    /// The members at its end. This Mac may not be one of them.
    let members: [SyncAdmission]
    /// Those that signed its statements, in the order of their first, also when they are no members any more.
    let signers: [SyncAdmission]
    let recoveryKeyChanges: [RecoveryKeyChange]
}

extension SyncForkBranch {
    /// `chain` follows `child`.
    init(_ child: SyncDigest, on chain: SyncChain) {
        let statements = chain.path.drop { $0.digest != child }
        self.child = child
        members = chain.state.members
        signers = statements.reduce(into: []) { signers, statement in
            if !signers.contains(where: { $0.digest == statement.signer }), let signer = chain.state.admission(statement.signer) {
                signers.append(signer)
            }
        }
        recoveryKeyChanges = statements.compactMap { statement in
            let kind: RecoveryKeyChange.Kind? = if statement.body.clearsRecoveryKey {
                .removed
            } else if case .recovery(.set) = statement.body {
                .set
            } else {
                statement.body.recoveryKeysSet == nil ? nil : .replaced
            }
            return kind.map { .init(kind: $0, signer: statement.signer) }
        }
    }
}

extension SyncChainPass {
    /// The open forks on the path, in its order. Below a child that the path does not take, a statement was never
    /// verified and stays staged, so each side is followed anew, as if it were chosen: over all windows, because what a
    /// choice follows is what the person has to see. One window is in memory at a time, and of those before it only what
    /// is verified on each side.
    func openForks(_ rows: SyncChainRows, limit: Int, load: Load, identity: any DeviceIdentity) throws -> [SyncOpenFork] {
        let forks = chain.forks.filter { !$0.isChosen }
        var verified = [SyncDigest: [SyncStatement]](), branches = [SyncDigest: SyncForkBranch]()
        try eachWindow(of: rows, limit: limit, load: load, identity: identity) { stored, staged in
            for child in forks.flatMap(\.children) {
                let side = try SyncChain(statements: staged, verified: stored + (verified[child] ?? []), found: chain.found.digest,
                                         chosen: chosen.union([child]), following: chain.tip.digest)
                verified[child] = Array(side.admitted.values)
                branches[child] = SyncForkBranch(child, on: side)
            }
        }
        return forks.map { fork in SyncOpenFork(predecessor: fork.predecessor, branches: fork.children.compactMap { branches[$0] }) }
    }
}

extension SyncCoordinator {
    /// The person chose this branch, as `openForks` showed it: the choice is stored and the chain followed along it in one
    /// commit, and what the freeze held back applies. A branch that has changed meanwhile is shown again first, and so is
    /// one of a later fork (`changeNoLongerApplies`): a Remove above that one would end an earlier fork which nobody has
    /// decided. Needs the management session and fresh system authentication.
    ///
    /// When the chosen branch removed this Mac, the binding has ended, which `pass` then shows. A stored append of the
    /// other branch is gone, and its grant has ended. This asks the network for nothing, though it waits for its turn while an
    /// ordinary fetch runs. The Rotate that comes before any content follows the next fetch, and the choice is a change
    /// for which the schedule starts one (`SyncSchedule.localChange`).
    nonisolated func choose(_ branch: SyncForkBranch, using authenticator: ManagementAuthenticator) async throws {
        // Before the actor, which would do nothing else while the system asks.
        try await choose(branch, in: try vault.authorizeSyncChoice(using: authenticator))
    }

    private func choose(_ branch: SyncForkBranch, in session: UInt64) async throws {
        // The person does not wait for a fetch that was given longer. It keeps the pages it committed.
        if isFetchingSlowly { cancelCalls() }
        try await serialized { (turn: borrowing Turn) in
            guard self.vault.managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
            guard let admission = self.pass?.update.admission, try self.openForks.first?.branches.contains(branch) == true else {
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            try self.follow(turn, admission: admission, choosing: branch.child)
            // An append that nobody was told of is not on the chain any more if it lies on the other branch.
            if let settled = self.settled, self.pass?.chain.branch(of: settled.digest) != .followed { self.settled = nil }
            self.applyStaged(turn)
        }
    }
}
