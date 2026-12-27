import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// One batch of the send cycle (credential-sync spec → Sending; Transport seam). A cycle (`SendCycle.swift`) is a fetch
/// and then one turn after another, each in the coordinator's one-at-a-time order and under its own permit. A turn keeps
/// nothing but `SyncSendState` for the next: it builds what is due and reads the queue again, so an append, a fetch or a
/// change made meanwhile comes between two batches, and a turn that stops anywhere is made good by the next one, of this
/// process or another. Its commits, in order, and what a stop after each leaves:
///
/// 1. One for each version built, which leaves it in the queue.
/// 2. The handover: the versions of the batch are marked, and their values count as published. They stay in the queue.
/// 3. One for each outcome. A version that CloudKit saved without this Mac's hearing of it stays in the queue too, and the
///    fetched copy confirms it, or the one that the next send of it meets.
///
/// Every one of them runs under the turn's permit, and what it signs goes through `buildSyncVersions` and `makeHead`.
extension SyncCoordinator {
    /// Runs one turn. Returns whether another may follow at once. It throws when the permit ended, or the storage failed.
    func sendBatch() async throws -> Bool {
        try await serialized { (turn: borrowing Turn) in
            self.sending.next = nil
            guard try !self.awaitsLeave, let scope = self.sendScope, let pass = self.pass else { return false }
            try self.build(pass, turn)
            let now = self.clock.now(), sendsAll = scope == .everything
            let own = try self.vault.syncSendQueue(as: pass.update.admission, under: pass.chain.state.newestEpoch)
            let queue = try self.sending.ordered((own + self.itemRepairs(pass, besides: own))
                .filter { (sendsAll || $0.restrictionOnly) && self.sending.mayOffer($0, at: now) })
            // Also one that rests is an upload still to come. A repair is none: it saves again what a head lists already.
            let head = sendsAll ? try self.headDue(pass, uploads: own.contains { !self.sending.isLate($0) }, isAlone: queue.isEmpty) : nil
            let member = sendsAll ? try self.memberRepairDue(pass) : nil
            let replaced = sendsAll ? try self.recoveryEnvelopesToDelete(pass) : []
            guard head != nil || member != nil || !queue.isEmpty || !replaced.isEmpty || sendsAll && self.sending.looksForUnnamed else {
                return false
            }
            // Something is due. If a wait ends the cycle here or in this turn, the next one starts at the wait's end.
            self.sending.next = now
            if self.isWaiting { return false }
            do {
                let goesOn = try await self.turn(queue, head, member, replaced, pass, turn)
                self.sending.next = nil
                return goesOn
            } catch {
                if !self.isWaiting { self.sending.next = nil }
                throw error
            }
        }
    }

    private func turn(_ queue: [SyncQueuedSend], _ head: SyncDueHead?, _ member: SyncOutboundRecord?, _ replaced: [SyncDigest],
                      _ pass: SyncChainPass, _ turn: borrowing Turn) async throws -> Bool {
        // The first of the restrictions, so only a head that a statement waits for goes before them.
        if !replaced.isEmpty, head?.awaitedBy == nil { return try await delete(replaced, turn) }
        // A Mac that joins needs every statement before it can read anything else.
        if let member, head?.awaitedBy == nil, queue.first?.restricts != true { return try await repair(member, turn) }
        // A head that an Add waits for goes before the uploads that are late, and there are no others. Any other is of the
        // last class, before the bodies that take long: it is small, unless the library is very large.
        if let head, head.awaitedBy != nil || (queue.first.map { !$0.restricts && $0.usesAsset } ?? true) {
            return try await sendHead(over: head, pass, turn)
        }
        guard let first = queue.first else { return try await lookForUnnamed(turn) }
        if first.target == .unread { return try await readRecord(of: first, turn) }
        return try await send(first.usesAsset ? [first] : queue.prefix { !$0.usesAsset }.filter { $0.target != .unread }, pass, turn)
    }

    /// Builds what is due. An item that fails stops only itself: the others are in the queue all the same, the next turn
    /// tries it again, and the status says so.
    private func build(_ pass: SyncChainPass, _ turn: borrowing Turn) throws {
        do {
            // Never inside `turn.checked` (`Turn.permit`).
            try vault.buildSyncVersions(SyncBuildContext(
                permit: turn.permit, libraryID: libraryID, writerAdmission: pass.update.admission, epoch: pass.chain.state.newestEpoch,
                identity: signer(), frozen: isFrozen, nextCounter: counters.next))
            sending.buildFailure = nil
        } catch let ended as SyncTransportError {
            throw ended
        } catch {
            sending.buildFailure = error
        }
    }

    /// Sends as many of `sends` as one batch takes.
    private func send(_ sends: [SyncQueuedSend], _ pass: SyncChainPass, _ turn: borrowing Turn) async throws -> Bool {
        // Sealed one at a time, because the batch says how many it takes, and all of them may be far more.
        var rest = sends.prefix(sending.recordLimit), hasDropped = false
        let queue = AnyIterator<SyncOutboundRecord> {
            while let send = rest.popFirst() {
                do {
                    if let record = try self.sealed(send, pass) { return record }
                    guard send.isRepair else { continue }
                    // The item has another version since the pass that found the repair.
                    self.sending.repairs?.removeAll { $0.itemID == send.itemID }
                } catch {
                    self.sending.rest(send)
                }
                hasDropped = true
            }
            return nil
        }
        let chosen = SyncOutboundBatch.records(from: queue)
        let taken = sends.filter { send in chosen.saves.contains { $0.name == send.name } }
        // The last word before the transport: a restriction, a deletion or a decision may have taken a version back since it
        // was chosen. Nothing here waits between this and the call, so one recorded later finds the call and ends it.
        sending.repairs?.removeAll { repair in taken.contains { $0.itemID == repair.itemID } }
        let wanted = try turn.checked { try vault.handOverSyncVersions(taken, under: pass.chain.state.newestEpoch, at: clock.now()) }
        let sent = taken.filter { wanted.contains($0.itemID) }
        // Whatever took all of them back has announced itself, so the cycle goes round again for the rest. What cannot be
        // sealed rests, and the others are next.
        guard !sent.isEmpty else { return hasDropped }
        let batch = SyncOutboundBatch.records(from: chosen.saves.filter { record in sent.contains { $0.name == record.name } })
        let isRestriction = sent[0].restricts && !sent[0].isRepair
        let (outcomes, hasYielded) = await carry(batch, sent.filter { !$0.isRepair }, as: isRestriction ? .restriction : .other, turn)
        return try await settle(outcomes, of: sent.map { $0.isRepair ? .repair($0) : .version($0) }, under: pass.chain.state.newestEpoch,
                                hasYielded: hasYielded, turn)
    }

    /// Nil when the item no longer has that version.
    private func sealed(_ send: SyncQueuedSend, _ pass: SyncChainPass) throws -> SyncOutboundRecord? {
        try autoreleasepool {
            guard let version = try send.isRepair ? vault.syncSavedVersion(itemID: send.itemID, digest: send.digest)
                : vault.syncBuiltVersion(itemID: send.itemID, digest: send.digest) else { return nil }
            let epoch = pass.chain.state.newestEpoch
            let fields: Data? = if case .replacing(let fields) = send.target { fields } else { nil }
            return SyncOutboundRecord(name: send.name, epoch: epoch,
                                      body: try version.sealed(contentKey: newestContentKey(pass), wrapEpoch: epoch), systemFields: fields)
        }
    }

    /// What every record that this Mac sends is sealed under.
    func newestContentKey(_ pass: SyncChainPass) throws -> SymmetricKey {
        let epoch = pass.chain.state.newestEpoch
        guard let key = pass.keyring.epochKeys[epoch] else { throw SyncCoordinatorError.epochKeyMissing }
        return SyncKeys.contentKey(epochKey: key, libraryID: libraryID, epoch: epoch)
    }

    /// The record that the version would replace may be one that it does not cover, so Receiving takes it in first.
    private func readRecord(of send: SyncQueuedSend, _ turn: borrowing Turn) async throws -> Bool {
        let there: [SyncRecordName: SyncFetchedRecord]
        do {
            there = try await fetchRecords(named: [send.name], turn)
        } catch SyncTransportError.stalePermit {
            throw SyncTransportError.stalePermit
        } catch {
            // It says nothing about the other records, unless `call` has found that nothing can be sent now.
            // Nor was the version sent.
            if !isWaiting { sending.rest(send) }
            return true
        }
        if let record = there[send.name] {
            try await receive([(.version(send), record)], turn)
        } else {
            try turn.checked { try vault.forgetSyncServerRecord(itemID: send.itemID) }
            sending.meet(send)
        }
        return true
    }
}
