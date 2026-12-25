import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// A statement that seals envelopes anew: it ends an epoch as members go, after a choice at a fork, or with a recovery key,
/// or it sets the first one.
enum SyncRotation: Sendable {
    /// What becomes of the recovery key as a member is removed.
    enum RecoveryKey: Sendable {
        case keep, clear
        case replace(SyncRecoveryKey)
    }

    /// Lists every pending Leave, or none after a choice.
    case rotate
    /// `recoveryKey` is what the person chose.
    case remove(SyncDigest, exposure: SyncStatement.Exposure, recoveryKey: RecoveryKey)
    /// The only one that brings no epoch.
    case setRecoveryKey(SyncRecoveryKey)
    /// Ends the key that the person saw, which this statement had set.
    case replaceRecoveryKey(SyncDigest, with: SyncRecoveryKey)
    case removeRecoveryKey(SyncDigest)
}

extension SyncChainPass {
    /// The draft of a Remove, a Rotate or a Recovery after this chain (credential-sync spec → Membership statements →
    /// Departed entries, New epochs): what departs, a fresh key for the next epoch, and envelopes with it and the epochs in
    /// use, which `SyncChainDraft` seals for exactly the members left. An append asks for it again on each attempt, so that
    /// all of it comes from the chain and the library as they are then. Nil when the target is no other member any more, or
    /// the recovery key is another than the one that the person saw. While a Leave is pending a Remove throws
    /// `leavePending`, so a flow that removes a Mac appends the Rotate first, and `recoveryKeySetter` unless it clears the key
    /// that its target set. A Recovery throws why it may not go now (`recoveryKeyRefusal`).
    func draft(for rotation: SyncRotation, in vault: Vault) throws -> SyncChainDraft? {
        let state = chain.state, epoch = state.newestEpoch + 1, body: SyncStatement.Body
        var departing = Set<SyncDigest>(), newKey: SyncRecoveryKey?
        switch rotation {
        case .rotate:
            departing = Set(state.admissions.filter { $0.departure.map { state.pendingLeaves.contains($0.statement) } == true }.map(\.digest))
            // The key of the one who set it goes with it; nobody chose that.
            let clears = state.recoveryKey.map { departing.contains($0.setter) } == true
            body = .rotate(leaves: state.pendingLeaves, newEpoch: epoch, departed: [], recoveryKey: clears ? .clear : .keep)
        case .remove(let target, let exposure, let recoveryKey):
            guard state.isMember(target), target != update.admission else { return nil }
            // Before the library is read and anything is signed: the chain refuses both.
            guard state.pendingLeaves.isEmpty else { throw SyncChainViolation.leavePending }
            if case .clear = recoveryKey {} else if state.recoveryKey?.setter == target { throw SyncChainViolation.recoveryKeySetter }
            departing = [target]
            let change: SyncStatement.RecoveryKeyChange
            switch recoveryKey {
            case .keep: change = .keep
            case .clear: change = .clear
            case .replace(let key):
                guard state.recoveryKey != nil else { return nil }
                (change, newKey) = (.replace(key.publicKeys), key)
            }
            body = .remove(target: target, exposure: exposure, newEpoch: epoch, departed: [], recoveryKey: change)
        case .setRecoveryKey(let key):
            if let refusal = try recoveryKeyRefusal(in: vault) { throw refusal }
            guard state.recoveryKey == nil else { return nil }
            (body, newKey) = (.recovery(.set(key.publicKeys)), key)
        case .replaceRecoveryKey(let setting, let key):
            if let refusal = try recoveryKeyRefusal(in: vault) { throw refusal }
            guard state.recoveryKey?.statement == setting else { return nil }
            (body, newKey) = (.recovery(.replace(key.publicKeys, newEpoch: epoch)), key)
        case .removeRecoveryKey(let setting):
            if let refusal = try recoveryKeyRefusal(in: vault) { throw refusal }
            guard state.recoveryKey?.statement == setting else { return nil }
            body = .recovery(.remove(newEpoch: epoch))
        }
        let eligibility = SyncEligibility(state: state, finalHeads: try SyncHeadPass.finalHeads(state, in: vault),
                                          departureExclusions: try vault.syncHeldDigests())
        // An envelope holds 255 epochs. Those left out are the oldest, which every member has from an earlier one.
        let used = try epochsInUse(in: vault).suffix(SyncEnvelope.maximumEpochCount - (body.newEpoch == nil ? 0 : 1))
        var keys = keyring.epochKeys.filter { used.contains($0.key) }
        if let epoch = body.newEpoch { keys[epoch] = SymmetricKey(size: .bits256) }
        return SyncChainDraft(body: body.listing(try vault.syncDepartedVersions(of: departing, eligibility: eligibility)), epochKeys: keys,
                              recoveryKey: newKey)
    }

    /// The epochs in use, ascending (credential-sync spec → Membership statements → New epochs): the newest, and each that
    /// wraps, or may wrap, a current item or the head of a current member as this Mac last fetched them. An envelope that is
    /// issued holds these, and none of them is retired (T10c). Whatever cannot be told counts: with a record of which
    /// nothing says the epoch every epoch is in use, and a member of whom no head is here may have written one since it
    /// came. Of an item or a head of this Mac's that nobody confirmed, every epoch that a send of it used counts. This Mac
    /// may hold no key for some of them, but those that it retired are left out.
    func epochsInUse(in vault: Vault) throws -> [UInt32] {
        let state = chain.state, wrapping = try vault.syncWrapEpochs(libraryID: chain.libraryID)
        let unknown = wrapping.isCertain
            ? state.members.filter { wrapping.heads[$0.digest] == nil }.map(\.firstEpoch).min() ?? state.newestEpoch : 1
        let sent = wrapping.sentHeads[update.admission] ?? []
        return state.epochsInUse(itemWrapEpochs: wrapping.items.union(unknown...state.newestEpoch).union(sent), headEpochs: wrapping.heads)
            .filter { !retired.contains($0) }
    }

    /// The members of a branch not chosen hold the epoch that the chosen one had at the fork, so a new one comes first
    /// before this Mac sends content: a Rotate, or a Remove, above the last fork. A Mac that was added above a fork has
    /// chosen there too.
    var owesRotation: Bool {
        guard !chain.hasOpenFork, let fork = chain.forks.last else { return false }
        return !chain.path.drop { $0.digest != fork.predecessor }.dropFirst().contains { $0.body.newEpoch != nil }
    }

    /// The pending Leaves that a Rotate still waits for: those whose final head is not here, or names a version that is not
    /// processed. One that names no head has nothing to wait for.
    func unsettledLeaves(in vault: Vault) throws -> [SyncDigest] {
        let state = chain.state, eligibility = SyncEligibility(state: state)
        return try state.admissions.compactMap { admission in
            guard let departure = admission.departure, state.pendingLeaves.contains(departure.statement),
                  case .left(_, .some) = departure.cause else { return nil }
            guard let head = try vault.syncHeads(of: [admission.digest]).first(where: eligibility.isFinalHead) else {
                return departure.statement
            }
            return try vault.syncAwaitsVersions(namedBy: head) ? departure.statement : nil
        }
    }
}

/// The Rotates that this Mac appends by itself (credential-sync spec → Membership statements → Pending Leaves; Freeze and
/// branch choice). That one is due follows from the chain and the library alone, so nothing has to remember it across a
/// restart, and another member's does as well.
extension SyncCoordinator {
    /// How long the Rotate waits for what a final head names.
    static let leaveWait: TimeInterval = 10 * 60

    /// Appends the Rotate that is due after a complete read, and applies what waited for it. A Mac that is still joining
    /// writes nothing.
    func rotateIfDue(_ turn: borrowing Turn) async throws {
        guard let pass, !pass.needsNewerVersion, try vault.syncBinding()?.isMember == true, try owesRotate(pass) else { return }
        do {
            // Judged again on what the append reads first, which may bring another Leave with a wait of its own.
            try await append(turn) { try self.owesRotate($0) ? $0.draft(for: .rotate, in: self.vault) : nil }
        } catch SyncCoordinatorError.changeNoLongerApplies, SyncCoordinatorError.needsNewerVersion {
            // What the append read first says so: another member's Rotate, say, or a head that shows more.
            return
        }
        applyStaged(turn)
    }

    /// `append` for a statement that the person waits for and that no pending Leave lets through: a Remove, or one that changes
    /// the recovery key. The Rotate goes first.
    func appendAfterLeaves(approvedBy grant: SyncSignatureGrant,
                           _ draft: @escaping @Sendable (SyncChainPass) throws -> SyncChainDraft?) async throws {
        makeRoom(for: .statement, readsItself: true)
        try await serialized { (turn: borrowing Turn) in
            try await self.resumeRemoval(turn)
            try await self.send(turn, grant)
            try await self.appendAfterLeaves(turn, approvedBy: grant, draft)
        }
    }

    /// `appendNext` with the same.
    func appendAfterLeaves(_ turn: borrowing Turn, approvedBy grant: SyncSignatureGrant? = nil,
                           _ draft: (SyncChainPass) throws -> SyncChainDraft?) async throws {
        var isRotated = false
        while true {
            do {
                try await appendNext(turn, approvedBy: grant, draft)
                break
            } catch SyncChainViolation.leavePending {} catch SyncRecoveryKeyRefusal.leavePending {}
            try await rotateForLeaves(turn)
            isRotated = true
        }
        if isRotated { applyStaged(turn) }
    }

    /// Appends the Rotate that pending Leaves wait for, at once: it waits for nothing that a leaver's last head names. Another
    /// member's may be there already.
    func rotateForLeaves(_ turn: borrowing Turn) async throws {
        do {
            try await appendNext(turn) { $0.chain.state.pendingLeaves.isEmpty ? nil : try $0.draft(for: .rotate, in: self.vault) }
        } catch SyncCoordinatorError.changeNoLongerApplies where pass?.update.ended == nil {}
    }

    /// Whether a Rotate comes next and nothing speaks against it. While frozen this Mac waits: it may have been removed, and
    /// its statement would make a fork, and what a leaver wrote stays staged, though a Rotate is to list it. What a head says
    /// counts also when the freeze could not be stored. Without every key, the others would have to do without some epoch
    /// as well.
    private func owesRotate(_ pass: SyncChainPass) throws -> Bool {
        guard !isFrozen, pass.evidence.isEmpty, pass.missingEnvelopes.isEmpty else { return false }
        guard !pass.chain.state.pendingLeaves.isEmpty else { return pass.owesRotation }
        guard isApplied else { return false }
        let now = clock.now()
        return try pass.unsettledLeaves(in: vault).allSatisfy { leave in
            leaveWaits[leave].map { now.timeIntervalSince($0) >= Self.leaveWait } == true
        }
    }

    /// After an applied fetch: starts the wait of each pending Leave that still has one, and ends the others. A wait goes on
    /// over later fetches, whatever each of them brings, and starts again with a new run of the App.
    func noteLeaves(_ pass: SyncChainPass) throws {
        let now = clock.now()
        leaveWaits = Dictionary(uniqueKeysWithValues: try pass.unsettledLeaves(in: vault).map { ($0, leaveWaits[$0] ?? now) })
    }
}
