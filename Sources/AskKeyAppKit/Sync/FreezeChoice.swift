import AskKeyDevices
import AskKeyVault
import Foundation

/// A fork that this Mac has not decided, as the chooser shows it (credential-sync spec → Freeze and branch choice).
struct SyncOpenFork: Equatable, Sendable {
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

    /// `chain` follows `child`.
    fileprivate init(_ child: SyncDigest, on chain: SyncChain) {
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
    /// verified and stays staged, so each side is followed anew, as if it were chosen, over what one window holds.
    func openForks(_ rows: SyncChainRows, load: Load, identity: any DeviceIdentity) throws -> [SyncOpenFork] {
        let statements = try statements(rows, limit: SyncStagedRow.budget, load: load, identity: identity)
        return try chain.forks.filter { !$0.isChosen }.map { fork in
            SyncOpenFork(predecessor: fork.predecessor, branches: try fork.children.map { child in
                SyncForkBranch(child, on: try SyncChain(statements: statements.staged, verified: statements.stored, found: chain.found.digest,
                                                        chosen: chosen.union([child]), following: chain.tip.digest))
            })
        }
    }
}

extension SyncCoordinator {
    /// What the person has to choose between; empty without an open fork. It asks nobody and changes nothing.
    var openForks: [SyncOpenFork] {
        get throws {
            guard let pass, pass.chain.hasOpenFork else { return [] }
            return try pass.openForks(try vault.syncChainRows(binding: bindingID), load: load, identity: identity)
        }
    }

    /// The person chose this branch, as `openForks` showed it: the choice is stored and the chain followed along it in one
    /// commit, and what the freeze held back applies. A branch that has changed meanwhile is shown again first
    /// (`changeNoLongerApplies`). Needs the management session and fresh system authentication.
    ///
    /// When the chosen branch removed this Mac, the binding has ended, which `pass` then shows. A stored append of the
    /// other branch is gone, and its grant has ended. The Rotate that comes before any content is appended at once if
    /// that is possible, and otherwise after a later fetch, so its failure is none of the choice.
    nonisolated func choose(_ branch: SyncForkBranch, using authenticator: ManagementAuthenticator) async throws {
        // Before the actor, which would do nothing else while the system asks.
        try await choose(branch, in: try vault.authorizeSyncChoice(using: authenticator))
    }

    private func choose(_ branch: SyncForkBranch, in session: UInt64) async throws {
        // The person does not wait for a fetch that was given longer. It keeps the pages it committed.
        if isFetchingSlowly { transport.cancelAll() }
        try await serialized { permit in
            guard self.vault.managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
            guard let admission = self.pass?.update.admission, try self.openForks.contains(where: { $0.branches.contains(branch) }) else {
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            try self.follow(permit, admission: admission, choosing: branch.child)
            // An append that nobody was told of is not on the chain any more if it lies on the other branch.
            if let settled = self.settled, self.pass?.chain.branch(of: settled.digest) != .followed { self.settled = nil }
            self.applyStaged(permit)
            try? await self.rotateIfDue(permit)
        }
    }
}
