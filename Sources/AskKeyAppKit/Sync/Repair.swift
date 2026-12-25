import AskKeyDevices
import AskKeyVault
import Foundation

/// Repair (credential-sync spec → Sending → Repair): what CloudKit lost, or returns in an older state, is saved again. It is
/// no cycle of its own but more entries of the send cycle, which offers them only when content may be sent, so after an
/// applied complete fetch and never on a frozen Mac. They wait for this Mac's own changes of their class and kind, end no
/// call that runs, and give way to a restriction like any upload.
///
/// The item records to rewrap (`Rewrap.swift`) are found with those to repair, and go the same way.
///
/// Every save names the record last seen, so one that changed meanwhile goes through Receiving. Its commits, in order, and
/// what a stop after each leaves:
///
/// 1. A record that is missing is staged as deleted, by a page or once it was looked for by name (`lookForUnnamed`). The
///    pass over the stage makes that a repair which is due.
/// 2. The handover, which begins the record's hour and keeps the epoch in use. Without an answer it is due again after it.
/// 3. The answer. If it is lost, the next fetch, or the record that the next repair meets, says the same.
extension SyncCoordinator {
    /// The item records to repair or rewrap now. Only a pass over the items, or the end of an hour, makes more of them, and a
    /// fetch comes sooner than that, so they are looked for once after each, and after a rewrap that did not get through. A
    /// change made here since then goes itself, so its item's is left out: `own` are those.
    func itemRepairs(_ pass: SyncChainPass, besides own: [SyncQueuedSend]) throws -> [SyncQueuedSend] {
        let due = try sending.repairs
            ?? vault.syncRepairs(under: pass.chain.state.newestEpoch, except: itemsElsewhere(pass), rewrapping: pass.rewraps(in: vault),
                                 at: clock.now()).due
        sending.repairs = due
        let changed = Set(own.map(\.itemID))
        return due.filter { !changed.contains($0.itemID) }
    }

    /// The items of which another member has a version that is not here. Its own Mac repairs that one, and this Mac's would
    /// bring back what it replaced.
    private func itemsElsewhere(_ pass: SyncChainPass) -> Set<SyncID> {
        pass.chain.state.members.reduce(into: []) { $0.formUnion(missing[$1.digest, default: [:]].keys) }
    }

    /// The records of the followed path, and of the recovery envelope that its newest key still has, each with every field that
    /// its repair saves. Never the tip, which the next append writes, nor one of which the copy here is not whole either: that
    /// one is another member's.
    private func memberRepairs(_ pass: SyncChainPass) throws -> [(SyncMemberRecordRepair, SyncOutboundRecord)] {
        let envelope = pass.chain.state.recoveryKey == nil ? nil : pass.chain.path.last { $0.recoveryEnvelope != nil }?.recoveryEnvelope
        let names = pass.chain.path.map(\.recordName) + [envelope.map(SyncRecordName.recoveryEnvelope)].compactMap { $0 }
        return try vault.syncMemberRepairs(of: names, at: clock.now()).compactMap { repair in
            try whole(repair, pass).map { (repair, $0) }
        }
    }

    private func whole(_ repair: SyncMemberRecordRepair, _ pass: SyncChainPass) throws -> SyncOutboundRecord? {
        switch repair.name {
        case .statement(let digest):
            guard let statement = pass.chain.path.first(where: { $0.digest == digest }), let kept = try vault.syncChainRecord(of: digest),
                  statement.isWhole(kept), let body = kept.body else { return nil }
            return SyncOutboundRecord(name: repair.name, epoch: 0, body: body, envelopes: kept.envelopes, enrollmentTag: kept.enrollmentTag,
                                      systemFields: repair.systemFields)
        case .recoveryEnvelope:
            guard let kept = try keptRecoveryEnvelope, kept.recoveryRecordName == repair.name else { return nil }
            return SyncOutboundRecord(name: repair.name, epoch: 0, body: kept.bytes, systemFields: repair.systemFields)
        case .item, .head, .tip: return nil
        }
    }

    /// Nil also for one that does not read, which stops no other repair.
    private var keptRecoveryEnvelope: SyncEnvelope? {
        get throws { try vault.syncRecoveryEnvelope().flatMap { try? SyncEnvelope(bytes: $0) } }
    }

    /// The first of them to save now.
    func memberRepairDue(_ pass: SyncChainPass) throws -> SyncOutboundRecord? { try memberRepairs(pass).first { $0.0.isDue }?.1 }

    /// Alone, and not as a statement batch, which would write the tip too.
    func repair(_ record: SyncOutboundRecord, _ turn: borrowing Turn) async throws -> Bool {
        try turn.checked { try vault.handOverSyncMemberRepair(record.name, at: clock.now(), binding: bindingID) }
        let (outcomes, hasYielded) = await carry(.records(from: [record]), [], as: .other, turn)
        return try await settle(outcomes, of: [.member(record.name)], under: 0, hasYielded: hasYielded, turn)
    }

    // MARK: A read of the whole zone

    /// A read of the whole zone reports no deletion. What this Mac has seen in CloudKit and no page named may be gone, but
    /// may also have come since, or have been saved by this Mac itself. Kept only in memory: a relaunch gives them up.
    func noteUnnamed(_ named: Set<String>, _ pass: SyncChainPass) throws {
        let members = try pass.chain.path.map(\.recordName) + [keptRecoveryEnvelope?.recoveryRecordName].compactMap { $0 }
        sending.unnamed = try (members + vault.syncSeenItems()).filter { !named.contains($0.text) }
    }

    /// Asks which of some of them are missing. Those are staged as deleted; of the others there is nothing to say. It comes
    /// after everything that there is to send.
    func lookForUnnamed(_ turn: borrowing Turn) async throws -> Bool {
        let names = sending.nextUnnamed, missing: Set<SyncRecordName>
        do {
            missing = try await missingRecords(named: names, turn)
        } catch SyncTransportError.stalePermit {
            throw SyncTransportError.stalePermit
        } catch {
            sending.restUnnamed(names)
            return true
        }
        if !missing.isEmpty, let pass {
            try stage([], deletions: names.filter(missing.contains), turn)
            try follow(turn, admission: pass.update.admission)
            applyStaged(turn)
        }
        sending.unnamed.removeAll(where: Set(names).contains)
        return true
    }

    // MARK: Status

    /// How many records wait for a repair, and how many were damaged again after one.
    var repairCounts: (waiting: Int, repeated: Int) {
        get throws {
            guard let pass else { return (0, 0) }
            let items = try vault.syncRepairs(under: pass.chain.state.newestEpoch, except: itemsElsewhere(pass), at: clock.now())
            let members = try memberRepairs(pass).map(\.0)
            return (items.waitingCount + members.count(where: \.isNeeded), items.repeatedCount + members.count(where: \.isRepeated))
        }
    }
}

extension SyncSendState {
    /// It could not be asked for them now, so the others are first after the next scheduled fetch.
    mutating func restUnnamed(_ names: [SyncRecordName]) {
        unnamed = unnamed.filter { !names.contains($0) } + names
        begin(.unnamed)
    }
}
