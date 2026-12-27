import AskKeyDevices
import AskKeyVault
import Foundation

/// This Mac's next head, as far as it is known before it is signed.
struct SyncDueHead {
    /// The record that it replaces; nil creates it.
    let systemFields: Data?
    /// The Add that names a head of this Mac's that CloudKit does not have yet, so this one does not wait for its minute.
    let awaitedBy: SyncDigest?
}

/// This Mac's head (credential-sync spec → Heads; Sending → Unconfirmed versions). Whether one is due follows from what
/// is stored: the last one that CloudKit saved says something else than this Mac has to say now. So one that was lost on
/// the way needs no note of its own, and it is never sent again: the next one is made anew, under the newest epoch and
/// with a fresh counter. Only its epoch is stored, before it goes.
extension SyncCoordinator {
    /// Nil when nothing is due, or not yet; then `nextSend` says when. At most one goes out in a minute, but for one that a
    /// new Add waits for: that goes at once, whatever became of those before it. If it is lost itself, the next one has its
    /// minute too, and waits for no fetch.
    ///
    /// The new Mac takes the library to be what that one lists, and it lists only what CloudKit has. So none goes while there
    /// are `uploads`, also no other, because its counter would be as good as the one that the Add names.
    ///
    /// `isAlone` says that nothing else goes. Then one is also due after a full storage, though it says nothing new: only a
    /// save shows that there is room again.
    func headDue(_ pass: SyncChainPass, uploads: Bool, isAlone: Bool) throws -> SyncDueHead? {
        guard let own = pass.chain.state.admission(pass.update.admission), own.isCurrent else { return nil }
        let last = try vault.syncOwnHead(of: own.digest, named: .head(own.member.headID))
        guard !last.isHeldBack else { return nil }
        let awaitedBy = pass.chain.path.last { statement in
            guard statement.signer == own.digest, case .add(_, _, let counter) = statement.body else { return false }
            // The chain pass has taken it as a floor, so the next head's is above it.
            return SyncCounterSource.floor(counter) > last.head?.counter ?? 0
        }?.digest
        if awaitedBy != nil, uploads { return nil }
        let looksForRoom = isAlone && sending.isOverQuota
        guard try awaitedBy != nil || !sending.isHeadResting && (looksForRoom || hasNews(pass, since: last.head)) else { return nil }
        if let sent = sending.lastHead, awaitedBy == nil || awaitedBy == sent.awaitedBy, clock.now() < sent.time + SyncSendState.headInterval {
            sending.next = sent.time + SyncSendState.headInterval
            return nil
        }
        return SyncDueHead(systemFields: sending.headFields ?? last.systemFields, awaitedBy: awaitedBy)
    }

    /// Whether a head made now says something else than `last` of the chain or the library. The epoch changes only with the
    /// chain, and the open branches only with a version.
    private func hasNews(_ pass: SyncChainPass, since last: SyncHead?) throws -> Bool {
        guard let last, last.chainDigest == pass.chain.tip.digest else { return true }
        return try Set(vault.syncHeadLists(libraryID: libraryID).versions) != Set(last.versions)
    }

    /// Whether CloudKit has confirmed something of this Mac's that `last` does not name. The others hold back what the final
    /// head of a Mac that left does not name; what they wrote themselves changes nothing about that.
    func hasOwnNews(since last: SyncHead) throws -> Bool {
        let device = counters.device
        let named = Dictionary(last.versions.map { ($0.itemID, $0.vector.counter(for: device)) }) { first, _ in first }
        return try vault.syncHeadLists(libraryID: libraryID).versions.contains { $0.vector.counter(for: device) > named[$0.itemID] ?? 0 }
    }

    func sendHead(over due: SyncDueHead, _ pass: SyncChainPass, _ turn: borrowing Turn) async throws -> Bool {
        // Also for one that cannot be made, or an awaited one would be tried without an end.
        sending.lastHead = (clock.now(), due.awaitedBy)
        let head: SyncHead, body: Data
        do {
            head = try makeHead()
            body = try head.sealed(contentKey: newestContentKey(pass))
            try handOver(head, turn)
        } catch let ended as SyncTransportError {
            throw ended
        } catch {
            // It must not hold up the items.
            sending.restHead()
            return true
        }
        let (outcomes, hasYielded) = await carry(head, body, over: due.systemFields, as: due.awaitedBy == nil ? .other : .statement, turn)
        return try await settle(outcomes, of: [.head(head)], under: head.epoch, hasYielded: hasYielded, turn)
    }

    /// Saves a head that says how this Mac stands now, and returns it once CloudKit has that very one, so that a statement
    /// can name it by its counter and digest: a Leave. Whatever this Mac still has to send is not in it, so that goes first.
    ///
    /// It goes at once, before everything else, like an append (`makeRoom`), and reads first as one does. The same head goes
    /// over whatever other copy the server turns out to have. If no answer came, the record is read by name; when CloudKit
    /// does not have this head then, it is not sent again. Whatever this throws, a statement can name no head yet, and the
    /// next call makes a fresh one.
    func saveHead() async throws -> SyncHead {
        makeRoom(for: .statement, readsItself: true)
        return try await serialized { try await self.saveHead($0) }
    }

    /// The same as a step of an operation that has the turn. A Leave follows in the same operation, or this Mac's
    /// next head could take the place of the one that it names. `check` has the last word before the head is made.
    func saveHead(_ turn: borrowing Turn, if check: () throws -> Void = {}) async throws -> SyncHead {
        try await read(turn)
        try check()
        guard let made = pass else { throw SyncCoordinatorError.notApplied }
        let head = try makeHead(), body = try head.sealed(contentKey: newestContentKey(made)), name = SyncRecordName.head(head.headID)
        // Whatever becomes of it, the next one that nothing waits for has its minute.
        defer { sending.lastHead = (clock.now(), nil) }
        func own() throws -> SyncOwnHead { try vault.syncOwnHead(of: head.memberAdmission, named: name) }
        for _ in 0..<SyncSendState.meetingLimit {
            // What a read brought meanwhile may forbid it, and so may the record that is there (Sending → Before every send).
            let last = try own()
            guard let pass, pass.allowsBuilding, !isFrozen, pass.chain.state.newestEpoch == head.epoch, !last.isHeldBack,
                  last.head?.counter ?? 0 < head.counter else { break }
            try handOver(head, turn)
            let (outcomes, _) = await carry(head, body, over: sending.headFields ?? last.systemFields, as: .statement, turn)
            _ = try await settle(outcomes, of: [.head(head)], under: head.epoch, hasYielded: false, turn)
            if case .failed(let error) = outcomes[name] ?? .failed(.other), error != .recordMissing {
                if let there = try await fetch([name], turn)[name] { try await receive([(.head(head), there)], turn) }
                guard try own().head?.digest == head.digest else { throw error }
            }
            if try own().head?.digest == head.digest {
                sending.confirmHead()
                return head
            }
        }
        throw SyncCoordinatorError.headNotSaved
    }

    private func handOver(_ head: SyncHead, _ turn: borrowing Turn) throws {
        try turn.checked { try vault.handOverSyncHead(head, binding: bindingID) }
    }

    private func carry(_ head: SyncHead, _ body: Data, over systemFields: Data?, as rank: SyncSendClass,
                       _ turn: borrowing Turn) async -> (outcomes: [SyncRecordName: SyncSendOutcome], hasYielded: Bool) {
        let record = SyncOutboundRecord(name: .head(head.headID), epoch: head.epoch, body: body, systemFields: systemFields)
        return await carry(.records(from: [record]), [], as: rank, turn)
    }
}
