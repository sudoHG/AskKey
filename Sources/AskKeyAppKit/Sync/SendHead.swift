import AskKeyDevices
import AskKeyVault
import Foundation

/// This Mac's next head, as far as it is known before it is signed.
struct SyncDueHead {
    /// The record that it replaces; nil creates it.
    let systemFields: Data?
    /// A statement names a head of this Mac's that CloudKit does not have yet, so it goes before everything else.
    let isAwaited: Bool
}

/// This Mac's head (credential-sync spec → Heads; Sending → Unconfirmed versions). Whether one is due follows from what
/// is stored: the last one that CloudKit saved says something else than this Mac has to say now. So one that was lost on
/// the way needs no note of its own, and it is never sent again: the next one is made anew, under the newest epoch and
/// with a fresh counter.
extension SyncCoordinator {
    /// Nil when nothing is due, or not yet; then `nextSend` says when. At most one goes out in a minute, but for one that a
    /// statement waits for.
    func headDue(_ pass: SyncChainPass) throws -> SyncDueHead? {
        guard !sending.isHeadResting, let own = pass.chain.state.admission(pass.update.admission), own.isCurrent else { return nil }
        let last = try vault.syncOwnHead(of: own.digest, named: .head(own.member.headID))
        guard !last.isHeldBack else { return nil }
        let isAwaited = pass.chain.path.contains { statement in
            guard statement.signer == own.digest, case .add(_, _, let counter) = statement.body else { return false }
            // The chain pass has taken it as a floor, so the next head's is above it.
            return SyncCounterSource.floor(counter) > last.head?.counter ?? 0
        }
        guard try isAwaited || hasNews(pass, since: last.head) else { return nil }
        if !isAwaited, let sent = sending.lastHead, clock.now() < sent + SyncSendState.headInterval {
            sending.next = sent + SyncSendState.headInterval
            return nil
        }
        return SyncDueHead(systemFields: sending.headFields ?? last.systemFields, isAwaited: isAwaited)
    }

    /// Whether a head made now says something else than `last` of the chain or the library. The epoch changes only with the
    /// chain, and the open branches only with a version.
    private func hasNews(_ pass: SyncChainPass, since last: SyncHead?) throws -> Bool {
        guard let last, last.chainDigest == pass.chain.tip.digest else { return true }
        return try Set(vault.syncHeadLists(libraryID: libraryID).versions) != Set(last.versions)
    }

    func sendHead(over due: SyncDueHead, _ pass: SyncChainPass, _ permit: SyncPermit) async throws -> Bool {
        let head: SyncHead, record: SyncOutboundRecord
        do {
            head = try makeHead()
            record = SyncOutboundRecord(name: .head(head.headID), epoch: head.epoch, body: try head.sealed(contentKey: newestContentKey(pass)),
                                        systemFields: due.systemFields)
        } catch {
            // It must not hold up the items.
            sending.isHeadResting = true
            return true
        }
        sending.lastHead = clock.now()
        let outcomes = await transport.send(.records(from: [record]), permit: permit)
        return try await settle(outcomes, of: [.head(head)], permit)
    }
}
