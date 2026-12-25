import AskKeyDevices
import AskKeyVault
import Foundation

/// What a batch of the cycle carried under one name.
enum SyncSentRecord {
    case version(SyncQueuedSend)
    case head(SyncHead)
    /// A repair or a rewrap of an item's record, or a repair of a statement's or the recovery envelope. When a repair's record
    /// may be saved once more is for its hour to say, whatever the answer. A rewrap rests like a version.
    case repair(SyncQueuedSend)
    case member(SyncRecordName)
    /// Of a replaced recovery envelope.
    case deletion(SyncDigest)

    var name: SyncRecordName {
        switch self {
        case .version(let send), .repair(let send): send.name
        case .member(let name): name
        case .deletion(let envelope): .recoveryEnvelope(envelope)
        case .head(let head): .head(head.headID)
        }
    }

    fileprivate var isRewrap: Bool { if case .repair(let send) = self { send.isRewrap } else { false } }
}

private extension SyncSendOutcome {
    var isSaved: Bool { if case .saved = self { true } else { false } }
}

/// What becomes of each record of a batch (credential-sync spec → Transport seam). Every write is under the permit of
/// the turn that sent it, so an answer that comes after its end changes nothing here.
extension SyncCoordinator {
    /// Returns whether the cycle goes on. `epoch` is the one that the batch was sealed under, and `hasYielded` says that the
    /// call was cancelled for something that goes before it.
    func settle(_ outcomes: [SyncRecordName: SyncSendOutcome], of sent: [SyncSentRecord], under epoch: UInt32, hasYielded: Bool,
                _ turn: borrowing Turn) async throws -> Bool {
        noteSend(outcomes)
        if sent.contains(where: { $0.isRewrap && outcomes[$0.name]?.isSaved != true }) { sending.repairs = nil }
        var goesOn = true, met: [(sent: SyncSentRecord, record: SyncFetchedRecord)] = []
        for record in sent {
            switch outcomes[record.name] ?? .failed(.other) {
            case .saved(let fields): try confirm(record, fields, under: epoch, turn)
            case .changedOnServer(let there): met.append((record, there))
            case .deleted: try noteGone(record, turn)
            case .failed(let error):
                switch error {
                case .recordMissing: try createNext(record, turn)
                case .tooLarge: try refuse(record, among: sent.count, turn)
                // Nothing goes any more, and the status says why.
                case .quotaExceeded, .zoneMissing, .accountUnavailable, .notResponding, .stalePermit: goesOn = false
                // The next turn finds the wait and ends the cycle until then.
                case .rateLimited, .networkUnavailable: break
                // CloudKit may have it or not.
                case .timedOut, .cancelled, .other: leave(record, error, hasYielded: hasYielded && error == .cancelled)
                }
            }
        }
        guard goesOn else { return false }
        if !met.isEmpty { try await receive(met, turn) }
        return true
    }

    /// Notes what a send says about more than its own records, whoever sent it.
    func noteSend(_ outcomes: [SyncRecordName: SyncSendOutcome]) {
        var isSaved = false, isFull = false
        for outcome in outcomes.values {
            switch outcome {
            case .saved, .deleted: isSaved = true
            case .changedOnServer: break
            case .failed(let error):
                note(error)
                if error == .quotaExceeded { isFull = true }
            }
        }
        if isFull { sending.noteFullStorage() } else if isSaved { sending.noteSaved() }
    }

    private func confirm(_ sent: SyncSentRecord, _ systemFields: Data, under epoch: UInt32, _ turn: borrowing Turn) throws {
        try store(sent) {
            switch sent {
            case .version(let send):
                // Never inside `turn.checked` (`Turn.permit`).
                try vault.confirmSyncVersion(itemID: send.itemID, digest: send.digest, wrapEpoch: epoch, systemFields: systemFields,
                                             permit: turn.permit)
                sending.confirm(send)
            case .head(let head):
                var settlement = SyncHeadSettlement()
                settlement.read[head.memberAdmission] = (head, systemFields)
                settlement.verified = [sent.name.text]
                try turn.checked { try vault.settleSyncHeads(settlement, binding: bindingID) }
                sending.confirmHead()
            case .repair(let send):
                try turn.checked { try vault.confirmSyncRepair(itemID: send.itemID, wrapEpoch: epoch, systemFields: systemFields) }
            case .member(let name): try turn.checked { try vault.noteSyncMemberRecord(name, .whole, binding: bindingID) }
            case .deletion: leave(sent, .other)
            }
        }
    }

    /// CloudKit has deleted the record, which only a deletion asks for, or never had it.
    private func noteGone(_ sent: SyncSentRecord, _ turn: borrowing Turn) throws {
        guard case .deletion(let envelope) = sent else { return leave(sent, .other) }
        try store(sent) { try turn.checked { try vault.noteSyncRecoveryEnvelopeGone(envelope, binding: bindingID) } }
    }

    /// CloudKit no longer has the record that this one was to replace, so the next save creates it.
    private func createNext(_ sent: SyncSentRecord, _ turn: borrowing Turn) throws {
        try store(sent) {
            switch sent {
            case .version(let send):
                try turn.checked { try vault.forgetSyncServerRecord(itemID: send.itemID) }
                sending.meet(send)
            case .head: sending.meetHead(leaving: nil)
            case .repair(let send): try turn.checked { try vault.forgetSyncServerRecord(itemID: send.itemID) }
            case .member(let name): try turn.checked { try vault.noteSyncMemberRecord(name, .missing, binding: bindingID) }
            case .deletion: try noteGone(sent, turn)
            }
        }
    }

    /// CloudKit refused `count` records for their size: half as many go next. One that is refused alone never goes again.
    private func refuse(_ sent: SyncSentRecord, among count: Int, _ turn: borrowing Turn) throws {
        sending.halve(count)
        guard count == 1 else { return }
        try store(sent) {
            switch sent {
            case .version(let send): try turn.checked { try vault.refuseSyncVersion(itemID: send.itemID, digest: send.digest) }
            case .head, .repair, .deletion: leave(sent, .tooLarge)
            case .member: break
            }
        }
    }

    /// CloudKit may have the record or not. When it is sent again, `SyncSendState` says; a head never is: a fresh one
    /// replaces it.
    private func leave(_ sent: SyncSentRecord, _ error: SyncTransportError, hasYielded: Bool = false) {
        switch sent {
        case .version(let send): sending.leaveUnanswered(send, error, hasYielded: hasYielded, at: clock.now())
        case .head: sending.restHead()
        case .deletion(let envelope): sending.restDeletion(envelope)
        case .repair(let send) where send.isRewrap: sending.leaveUnanswered(send, error, hasYielded: hasYielded, at: clock.now())
        case .repair, .member: break
        }
    }

    /// A row that cannot be written concerns its own record. The end of the permit ends the turn.
    private func store(_ sent: SyncSentRecord, _ write: () throws -> Void) throws {
        do { try write() } catch let ended as SyncTransportError { throw ended } catch { leave(sent, .other) }
    }

    /// The server has another record under these names, so Receiving takes them in, after a fetch: one that is new may
    /// name a member, an epoch or an original that this Mac does not know yet, and must not be set aside for it. Then a
    /// version whose record is held or set aside waits with it, and the next turn sees what became of the others: the
    /// version still dominates and replaces the record, or it is this Mac's side of a conflict and is built anew.
    func receive(_ met: [(sent: SyncSentRecord, record: SyncFetchedRecord)], _ turn: borrowing Turn) async throws {
        try stage(met.map(\.record), turn)
        try await read(turn)
        for (sent, record) in met {
            switch sent {
            case .head: sending.meetHead(leaving: record.systemFields)
            // Nothing is met over a deletion, which replaces no record.
            case .deletion: leave(sent, .other)
            // Tried again over that record, unless Receiving took another version from it.
            case .repair(let send) where send.isRewrap: sending.meet(send)
            case .repair, .member: break
            case .version(let send):
                // Counted first: whatever fails below must not let a server keep the cycle busy.
                sending.meet(send)
                let digest = digest(of: record, named: send.name)
                let wait: SyncSendWait = digest.map { .held(digest: $0.rawValue) } ?? .setAside(recordName: send.name.text)
                _ = try turn.checked { try vault.waitSyncSend(itemID: send.itemID, digest: send.digest, on: wait) }
            }
        }
    }

    private func digest(of record: SyncFetchedRecord, named name: SyncRecordName) -> SyncDigest? {
        guard let epoch = UInt32(exactly: record.epoch), let key = pass?.keyring.epochKeys[epoch], let body = record.body,
              case .current(let version)? = try? SyncItemVersion.open(
                  record: body, name: name, libraryID: libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                  contentKey: SyncKeys.contentKey(epochKey: key, libraryID: libraryID, epoch: epoch)) else { return nil }
        return version.digest
    }
}
