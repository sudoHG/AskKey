import AskKeyDevices
import AskKeyVault
import Foundation

/// Something of this Mac's has not reached CloudKit, and the person has not said to leave without it.
struct SyncUnsentChanges: Error, Equatable {}

/// The Leave of a member, whether the person takes it out of sync or erases it (credential-sync spec → Removal, leaving, erase
/// and reset). It names this Mac's last head, which says what the others may keep, so the two go in one operation and nothing of this Mac's
/// goes between them. Whether this Mac has left, the binding says, whatever this returns or throws.
extension SyncCoordinator {
    /// A Leave that is stored already goes again as it is, with the head that it names. Only if there is none, or if it can
    /// never be on the chain, a new head and a new Leave follow.
    func leaveSync(_ reason: SyncStatement.LeaveReason = .leaveSync, approvedBy grant: SyncSignatureGrant, withoutUnsent: Bool) async throws {
        makeRoom(for: .statement, readsItself: true)
        try await serialized { (turn: borrowing Turn) in
            try await self.read(turn)
            guard self.pass?.update.ended == nil else { return }
            if let stored = try self.storedAppend, case .leave(_, let named) = stored.body {
                if let last = try self.lastHead, named == .init(counter: last.counter, digest: last.digest),
                   try !self.hasOwnNews(since: last) {
                    try await self.finishAppend(turn, approvedBy: grant)
                    guard self.pass?.update.ended == nil else { return }
                } else {
                    // Its flow has ended, or the gate has closed, since it was signed, and this Mac has gone on sending. The read
                    // has just asked for this one by name.
                    try self.drop(turn)
                }
            }
            let head = try await self.finalHead(turn, withoutUnsent: withoutUnsent)
            try await self.append(turn, approvedBy: grant) { _ in
                SyncChainDraft(body: .leave(reason, finalHead: .init(counter: head.counter, digest: head.digest)))
            }
        }
    }

    /// Saves the head for the Leave. While another Mac's Leave is pending none can go, so its Rotate goes first, at once.
    private func finalHead(_ turn: borrowing Turn, withoutUnsent: Bool) async throws -> SyncHead {
        for _ in 0..<SyncSendState.meetingLimit {
            if pass?.chain.state.pendingLeaves.isEmpty == false { try await rotateForLeaves(turn) }
            do {
                return try await saveHead(turn) {
                    // The last look: what the person changes once the head is made stays on this Mac.
                    guard try withoutUnsent || !hasUnsent else { throw SyncUnsentChanges() }
                }
            } catch SyncCoordinatorError.headNotSaved {
                // Another Leave may have come with what it read.
                guard pass?.chain.state.pendingLeaves.isEmpty == false else { throw SyncCoordinatorError.headNotSaved }
            }
        }
        throw SyncCoordinatorError.headNotSaved
    }

    private var hasUnsent: Bool {
        get throws {
            let sends = try vault.syncOutboundStatus(writer: counters.device)
            return !sends.waiting.isEmpty || sends.unreadableCount > 0
        }
    }

    /// The last head of this Mac's that CloudKit saved.
    private var lastHead: SyncHead? {
        get throws {
            guard let pass, let own = pass.chain.state.admission(pass.update.admission) else { return nil }
            return try vault.syncOwnHead(of: own.digest, named: .head(own.member.headID)).head
        }
    }

    /// A stored Leave may still be sent, so nothing of this Mac's goes after the head that it names.
    var awaitsLeave: Bool {
        get throws {
            guard grants.contains(where: \.isLive), let stored = try storedAppend, stored.kind == .leave else { return false }
            return grants.contains { $0.covers(stored) }
        }
    }
}
