import AskKeyDevices
import AskKeyVault

/// The Remove (credential-sync spec → Membership statements → Appending; Removal, leaving, erase and reset). It needs no
/// approval signature, so it can go on without the person: after a relaunch, and when the chain has moved. Every try derives
/// its statement anew from its order (`SyncRemovalOrder`), and only what a running order signed last is ever sent again.
extension SyncCoordinator {
    /// Goes on with the order for `target` that the person has just given. Unlike a fetch that goes on with it, nothing waits
    /// here: without a connection it has failed. It throws why it has, as its order says from then on, or why that still runs:
    /// the gate has closed.
    func remove(_ target: SyncDigest) async throws {
        makeRoom(for: .statement, readsItself: true)
        try await serialized { (turn: borrowing Turn) in
            // A fetch may have gone on with it meanwhile.
            guard let order = try self.runningRemovals.first(where: { $0.target == target }) else { return }
            try await self.remove(order, turn)
        }
    }

    /// `isAgain`: nobody waits for it, so what passes by itself does not end it.
    private func remove(_ order: SyncRemovalOrder, isAgain: Bool = false, _ turn: borrowing Turn) async throws {
        do {
            try await send(turn, nil)
            if pass?.chain.state.isMember(order.target) != false {
                try await appendAfterLeaves(turn) { try $0.draft(for: order, in: self.vault) }
            }
        } catch {
            // Whatever the call says: another member may have removed it too, or an answer was lost.
            guard pass?.chain.state.isMember(order.target) != false else { return settleRemovals(turn) }
            if isAgain, Self.passes(error) { throw error }
            try turn.checked {
                try vault.changeSyncRemovals(binding: bindingID) { orders in
                    for index in orders.indices where orders[index].target == order.target { orders[index].phase = .failed(.init(error)) }
                }
            }
            throw error
        }
        settleRemovals(turn)
    }

    /// It is over sooner or later, and says nothing about what was tried. While iCloud is full, the status says so.
    private static func passes(_ error: any Error) -> Bool {
        switch error {
        case SyncTransportError.networkUnavailable, SyncTransportError.timedOut, SyncTransportError.rateLimited,
             SyncTransportError.quotaExceeded, SyncCoordinatorError.tipKeepsMoving: true
        default: false
        }
    }

    private var runningRemovals: [SyncRemovalOrder] {
        get throws { try vault.syncRemovalOrders().filter { $0.phase == .running } }
    }

    /// Whether a stored statement is no Remove, or one that a running order signed last.
    func isOrdered(_ statement: SyncStatement) throws -> Bool {
        try statement.kind != .remove || runningRemovals.contains { $0.statement == statement.digest }
    }

    /// After a complete read: goes on with every Remove that a quit, a crash or a closed gate interrupted, or that lost its
    /// place on the chain to another statement. What becomes of each is in its order.
    func resumeRemovals(_ turn: borrowing Turn) async {
        for order in (try? runningRemovals) ?? [] { try? await remove(order, isAgain: true, turn) }
    }

    /// Ends the orders whose target is no member on the followed path, whoever has removed it. If that cannot be stored, the
    /// next fetch ends them.
    func settleRemovals(_ turn: borrowing Turn) {
        guard let pass, pass.update.ended == nil, (try? vault.syncRemovalOrders().isEmpty) == false else { return }
        try? turn.checked { try vault.changeSyncRemovals(binding: bindingID) { $0 = $0.compactMap(pass.settled) } }
    }
}

private extension SyncRemovalOrder.Failure {
    init(_ error: any Error) {
        self = switch error {
        case SyncCoordinatorError.forkOpen: .forkOpen
        case SyncCoordinatorError.needsNewerVersion: .needsNewerVersion
        case let error as SyncTransportError: .transport(error)
        default: .transport(.other)
        }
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
    /// Nil when the target is no other member any more. The key is cleared if the chain now demands that, or if it is the one
    /// that the person chose to clear, so that a Remove never fails over the key.
    func draft(for order: SyncRemovalOrder, in vault: Vault) throws -> SyncChainDraft? {
        let key = chain.state.recoveryKey, clears = key.map { $0.setter == order.target || $0.statement == order.clears } == true
        return try draft(for: .remove(order.target, exposure: order.exposure, recoveryKey: clears ? .clear : .keep), in: vault)
    }

    /// What this chain leaves of an order: nil once its target is no member and nothing is to be said about the new recovery
    /// key that was to come with it.
    func settled(_ order: SyncRemovalOrder) -> SyncRemovalOrder? {
        if chain.state.isMember(order.target) { return order }
        switch order.phase {
        case .removedWithoutNewKey: return order
        case .replacingKey:
            // This Mac's own statement brought it.
            if chain.path.contains(where: { $0.removes(order.target) && $0.signer == update.admission && $0.body.recoveryKeysSet != nil }) {
                return nil
            }
        case .running, .failed: if !order.hasLostNewKey { return nil }
        }
        var order = order
        order.phase = .removedWithoutNewKey(isKeySet: chain.state.recoveryKey != nil)
        return order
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
