import AskKeyDevices
import AskKeyVault
import Foundation

/// Retiring an epoch (credential-sync spec → Sending → Retiring an epoch): once no record that counts is under it and no
/// member can still write under it, this Mac lets go of its key. CloudKit's copies of the envelopes stay, and so do the
/// records of the statements here, but neither is read for them again (`SyncChainPass.accept`).
extension SyncChainPass {
    /// By admission, the epoch that the last head of each current member shows. A member whose head is not here, or is about
    /// a branch that this Mac does not follow, is left out.
    func shownEpochs(in vault: Vault) throws -> [SyncDigest: UInt32] {
        try chain.state.members.reduce(into: [:]) { shown, member in
            guard let head = try vault.syncHeads(of: [member.digest]).first,
                  chain.statement(at: head.chainPosition)?.digest == head.chainDigest else { return }
            shown[member.digest] = head.epoch
        }
    }

    /// The epochs that this Mac holds a key of and needs no more: older than what every current member shows, and not in use.
    /// While something of this Mac's is not confirmed none is, since a version that a decision took back leaves nothing that
    /// names its epoch.
    func epochsToRetire(in vault: Vault, as writer: DeviceID) throws -> Set<UInt32> {
        guard keyring.epochKeys.count > 1, unsettledAppend == nil else { return [] }
        let shown = try shownEpochs(in: vault)
        guard shown.count == chain.state.members.count, let oldest = shown.values.min() else { return [] }
        let older = Set(keyring.epochKeys.keys.filter { $0 < oldest })
        guard !older.isEmpty else { return [] }
        guard try vault.syncOutboundStatus(writer: writer).waiting.isEmpty else { return [] }
        return try older.subtracting(epochsInUse(in: vault))
    }

    /// The keys but those of `retired`, sealed to this Mac at its newest statement, once the envelope has been opened again and
    /// holds exactly these.
    func reseal(without retired: Set<UInt32>, identity: any DeviceIdentity) throws -> SyncOwnEnvelope {
        let kept = try SyncLibraryKeys(membershipKey: keyring.membershipKey, epochKeys: keyring.epochKeys.filter { !retired.contains($0.key) })
        let tip = chain.tip, admission = update.admission
        guard let card = chain.state.admission(admission)?.card, let signer = Self.signerCard(of: tip, on: chain) else {
            throw SyncRecordError.wrongBinding
        }
        let envelope = try SyncEnvelope.seal(kept, position: tip.position, predecessor: tip.predecessor, libraryID: chain.libraryID,
                                             to: .local(card, admission: admission))
        let keys = try envelope.open(identity: identity, purpose: .local, transcript: admission, libraryID: chain.libraryID)
            .accept(tip, signerCard: signer)
        guard keys.membershipKey == kept.membershipKey, keys.epochKeys == kept.epochKeys else { throw SyncRecordError.wrongBinding }
        return SyncOwnEnvelope(envelope, resealedAt: tip.digest, by: admission)
    }
}

extension SyncCoordinator {
    /// After an applied complete fetch. Whatever fails leaves every envelope and every key as they were, and the next fetch
    /// tries again. The keys in memory go with the pass that held them.
    func retireEpochs(_ turn: borrowing Turn) throws {
        guard sendScope == .everything, let pass else { return }
        let retired = try pass.epochsToRetire(in: vault, as: counters.device)
        guard !retired.isEmpty else { return }
        let reseal = try pass.reseal(without: retired, identity: signer())
        try turn.checked { try vault.replaceSyncEnvelopes(with: reseal, binding: bindingID) }
        try follow(turn, admission: pass.update.admission)
    }
}
