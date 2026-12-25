import AskKeyDevices
import AskKeyVault
import Foundation

extension SyncChain {
    /// The *current* recovery envelope: the one that the last statement on the followed path with one issued, while a key is
    /// set.
    var currentRecoveryEnvelope: SyncDigest? {
        state.recoveryKey == nil ? nil : path.last { $0.recoveryEnvelope != nil }?.recoveryEnvelope
    }

    /// Every other one that a statement on the followed path issued, in its order. Nobody needs them any more, whichever key
    /// they are sealed to.
    var replacedRecoveryEnvelopes: [SyncDigest] {
        var known = Set([currentRecoveryEnvelope].compactMap { $0 })
        return path.compactMap(\.recoveryEnvelope).filter { known.insert($0).inserted }
    }
}

/// What a member can say about the recovery key that is set, as values.
struct SyncRecoveryKeyStatus: Equatable, Sendable {
    /// The statement that set it, which names the key for whoever replaces or removes it.
    let statement: SyncDigest
    /// The admission that signed it, and when.
    let setter: SyncDigest
    let setAt: Date
    /// As far as this Mac knows, iCloud has the envelope that the key opens (`SyncRecoveryRows`).
    let isInCloud: Bool
    /// Nobody has confirmed here that they saved it: this Mac set it, or a choice at a fork has brought it in the place of
    /// another one.
    let isUnsaved: Bool
}

/// The recovery envelopes in the zone (credential-sync spec → Recovery key, rotation and restore). Every member keeps the
/// bytes of the current one, puts it back when it is lost (`Repair.swift`), and deletes the others. What there is to do
/// follows from the followed path and what is stored, so a stop anywhere loses nothing. Each of these is one commit:
///
/// 1. The bytes, which the issuer keeps from the moment its statement settles, and any other member from here on. Until then
///    this Mac does not take the envelope for saved, and deletes nothing.
/// 2. A deletion that CloudKit has confirmed. If the answer is lost, the record is deleted once more.
extension SyncCoordinator {
    /// Reads the staged recovery envelopes that the chain step left, after it: it reads only those of the envelope that this
    /// Mac kept before. They decide nothing about items or the chain, so whatever fails here is left for the next pass.
    func readRecoveryEnvelopes(_ turn: borrowing Turn, _ pass: SyncChainPass, isComplete: Bool) throws {
        let current = pass.chain.currentRecoveryEnvelope, replaced = Set(pass.chain.replacedRecoveryEnvelopes)
        // Until then a statement may still come that names one of the others.
        let dropsUnnamed = pass.isCurrent(afterCompleteFetch: isComplete, for: 0)
        var settlement = SyncRecoverySettlement(
            current: current, gone: try vault.syncRecoveryRows(current: current).gone.intersection(replaced),
            endsOffer: pass.chain.path.contains { $0.body.recoveryKeysSet != nil })
        for row in try vault.syncStagedRows(binding: bindingID) {
            guard case .recoveryEnvelope(let digest)? = SyncRecordName(text: row.name),
                  digest == current || replaced.contains(digest) || dropsUnnamed else { continue }
            let staged = try SyncChainPass.readable(row) { try vault.syncStagedRecord($0, binding: bindingID) }
            // One that was replaced goes whatever it holds.
            if let record = staged?.record, record.formatVersion > Int64(SyncLabel.formatVersion), !replaced.contains(digest) { continue }
            settlement.processed.append(row.sequence)
            guard let staged else { continue }
            if digest == current {
                settlement.read(staged)
            } else if staged.record != nil {
                settlement.gone.remove(digest)
            } else if replaced.contains(digest) {
                settlement.gone.insert(digest)
            }
        }
        try turn.checked { try vault.settleSyncRecoveryEnvelopes(settlement, binding: bindingID) }
    }

    /// The replaced envelopes that may still be in CloudKit, once it has the current one, or no key is set.
    func recoveryEnvelopesToDelete(_ pass: SyncChainPass) throws -> [SyncDigest] {
        let replaced = pass.chain.replacedRecoveryEnvelopes, current = pass.chain.currentRecoveryEnvelope
        guard !replaced.isEmpty else { return [] }
        let rows = try vault.syncRecoveryRows(current: current)
        guard current == nil || rows.isInCloud else { return [] }
        return replaced.filter { !rows.gone.contains($0) && sending.mayDelete($0) }
    }

    /// Deletes as many of them as one batch takes, and nothing else with them.
    func delete(_ envelopes: [SyncDigest], _ turn: borrowing Turn) async throws -> Bool {
        let next = Array(envelopes.prefix(sending.recordLimit))
        let (outcomes, hasYielded) = await carry(.deletions(from: next), [], as: .restriction, turn)
        return try await settle(outcomes, of: next.map { .deletion($0) }, under: 0, hasYielded: hasYielded, turn)
    }

    /// Nil while no key is set, or this Mac does not follow the chain.
    var recoveryKey: SyncRecoveryKeyStatus? {
        get throws {
            guard let pass, pass.update.ended == nil, let key = pass.chain.state.recoveryKey,
                  let statement = pass.chain.path.last(where: { $0.digest == key.statement }) else { return nil }
            let rows = try vault.syncRecoveryRows(current: pass.chain.currentRecoveryEnvelope)
            return SyncRecoveryKeyStatus(statement: key.statement, setter: key.setter, setAt: statement.createdAt, isInCloud: rows.isInCloud,
                                         isUnsaved: rows.unsaved?.contains(key.statement) ?? (key.setter == pass.update.admission))
        }
    }
}

private extension SyncRecoverySettlement {
    /// A staged row of the current envelope. A later one says more of the record, but the bytes count wherever they come from.
    mutating func read(_ staged: SyncStagedRecord) {
        setAside = nil
        guard let record = staged.record else {
            state = .missing
            return
        }
        if let current, let body = record.body, let whole = try? SyncEnvelope(record: body, name: .recoveryEnvelope(current)) {
            (envelope, state) = (whole, .whole)
        } else {
            (state, setAside) = (.setAside, SyncSetAsideRecord(recordName: staged.name, systemFields: record.systemFields))
        }
    }
}

extension SyncSendState {
    /// A deletion that failed waits for the next scheduled fetch.
    mutating func restDeletion(_ envelope: SyncDigest) { begin(.deletion(envelope)) }
}
