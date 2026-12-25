import AskKeyDevices
import AskKeyVault
import Foundation

/// This Mac's next head, as far as it is known before it is signed.
struct SyncDueHead {
    /// The record that it replaces; nil creates it.
    let systemFields: Data?
    /// The statement that names a head of this Mac's that CloudKit does not have yet, so it goes before everything else.
    let awaitedBy: SyncDigest?
}

/// This Mac's head (credential-sync spec → Heads; Sending → Unconfirmed versions). Whether one is due follows from what
/// is stored: the last one that CloudKit saved says something else than this Mac has to say now. So one that was lost on
/// the way needs no note of its own, and it is never sent again: the next one is made anew, under the newest epoch and
/// with a fresh counter. Only its epoch is stored, before it goes.
extension SyncCoordinator {
    /// Nil when nothing is due, or not yet; then `nextSend` says when. At most one goes out in a minute, but for one that a
    /// new statement waits for: that goes at once, whatever became of those before it. If it is lost itself, the next one
    /// has its minute too, and waits for no fetch.
    func headDue(_ pass: SyncChainPass) throws -> SyncDueHead? {
        guard let own = pass.chain.state.admission(pass.update.admission), own.isCurrent else { return nil }
        let last = try vault.syncOwnHead(of: own.digest, named: .head(own.member.headID))
        guard !last.isHeldBack else { return nil }
        let awaitedBy = pass.chain.path.last { statement in
            guard statement.signer == own.digest, case .add(_, _, let counter) = statement.body else { return false }
            // The chain pass has taken it as a floor, so the next head's is above it.
            return SyncCounterSource.floor(counter) > last.head?.counter ?? 0
        }?.digest
        guard try awaitedBy != nil || !sending.isHeadResting && hasNews(pass, since: last.head) else { return nil }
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

    func sendHead(over due: SyncDueHead, _ pass: SyncChainPass, _ permit: SyncPermit) async throws -> Bool {
        // Also for one that cannot be made, or an awaited one would be tried without an end.
        sending.lastHead = (clock.now(), due.awaitedBy)
        let head: SyncHead, body: Data
        do {
            head = try makeHead()
            body = try head.sealed(contentKey: newestContentKey(pass))
            try handOver(head, permit)
        } catch let ended as SyncTransportError {
            throw ended
        } catch {
            // It must not hold up the items.
            sending.restHead()
            return true
        }
        let (outcomes, hasYielded) = await carry(head, body, over: due.systemFields, as: due.awaitedBy == nil ? .other : .statement, permit)
        return try await settle(outcomes, of: [.head(head)], under: head.epoch, hasYielded: hasYielded, permit)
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

    /// The same as a step of an operation that runs under `permit`. A Leave follows in the same operation, or this Mac's
    /// next head could take the place of the one that it names.
    func saveHead(_ permit: SyncPermit) async throws -> SyncHead {
        try await read(permit)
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
            try handOver(head, permit)
            let (outcomes, _) = await carry(head, body, over: sending.headFields ?? last.systemFields, as: .statement, permit)
            _ = try await settle(outcomes, of: [.head(head)], under: head.epoch, hasYielded: false, permit)
            if case .failed(let error) = outcomes[name] ?? .failed(.other), error != .recordMissing {
                if let there = try await fetch([name], permit)[name] { try await receive([(.head(head), there)], permit) }
                guard try own().head?.digest == head.digest else { throw error }
            }
            if try own().head?.digest == head.digest {
                sending.confirmHead()
                return head
            }
        }
        throw SyncCoordinatorError.headNotSaved
    }

    private func handOver(_ head: SyncHead, _ permit: SyncPermit) throws {
        try permit.checked { try vault.handOverSyncHead(head, binding: bindingID) }
    }

    private func carry(_ head: SyncHead, _ body: Data, over systemFields: Data?, as rank: SyncSendClass,
                       _ permit: SyncPermit) async -> (outcomes: [SyncRecordName: SyncSendOutcome], hasYielded: Bool) {
        let record = SyncOutboundRecord(name: .head(head.headID), epoch: head.epoch, body: body, systemFields: systemFields)
        return await carry(.records(from: [record]), [], as: rank, permit)
    }
}
