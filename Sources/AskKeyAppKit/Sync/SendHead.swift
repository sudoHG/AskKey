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
/// with a fresh counter.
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
        let head: SyncHead, record: SyncOutboundRecord
        do {
            head = try makeHead()
            record = SyncOutboundRecord(name: .head(head.headID), epoch: head.epoch, body: try head.sealed(contentKey: newestContentKey(pass)),
                                        systemFields: due.systemFields)
        } catch {
            // It must not hold up the items.
            sending.restHead()
            return true
        }
        let outcomes = await transport.send(.records(from: [record]), permit: permit)
        return try await settle(outcomes, of: [.head(head)], under: head.epoch, permit)
    }
}
