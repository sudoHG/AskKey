import Foundation

extension DeviceMessenger {
    /// Finish previously authorized local removals before fetching through a reopened account.
    public func resumePairingUndos(permit: DeviceSendPermit) async throws {
        guard platform == .iOS, let owner = identity.frozenCard else { return }
        guard permit.belongs(to: upgradeAccess) else { throw DeviceMessageRefusal.bindingMismatch }
        let completed = try await registry.resumePairingUndos(owner: owner, permit: permit)
        guard !completed.isEmpty else { return }
        recoveredUndoRecords = (permit.epoch, Set(completed.keys))
        for peer in completed.values {
            undoWindows.remove { $0.pairingID == peer.pairingID && $0.peerID == peer.deviceID }
            if session?.pairingID == peer.pairingID { session?.close(.undoneByPeer) }
            if case .paired(_, peer.pairingID)? = expiredPhase { expiredPhase = .ended(.undoneByPeer) }
            await removalHook?(peer)
        }
    }

    /// Kinds 1–5 and 9 belong to a session, which verifies the sender.
    /// Requests, challenges, reveals and confirmations go to the current
    /// session; cancellations and withdrawals go to the session they name,
    /// which may be a retired one that can still undo its result.
    func handlePairingMessage(_ inner: InnerMessage, recordName: String, pskSession: PairingSessionID?,
                              now: Date, epoch: UInt64) async throws -> Outcome {
        let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch)
        let list = try await registry.list()
        guard permit.isValid else { return .busy }
        if sessionSendPermit?.isValid == false { abandonPairingForAccountChange() }
        let undo = inner.kind == .pairingWithdrawal || inner.kind == .pairingCancellation
        if undo, let pskSession,
           var committed = undoWindows.live(at: clock.now(), permit: permit, owner: identity.frozenCard).first(where: { $0.qr.sessionID == pskSession }) {
            let outcome = inner.kind == .pairingWithdrawal
                ? committed.handleWithdrawal(inner, now: now)
                : try committed.handlePeerMessage(inner, now: now, list: list)
            return await finish(outcome, sessionID: pskSession, record: recordName, permit: permit)
        }
        guard let current = session, undo || !current.added, current.isOpen(at: clock.now()),
              pskSession == current.qr.sessionID else {
            return .refused(.noSession, authenticated: false)
        }
        guard sessionSendPermit?.isValid == true else { return .busy }
        let outcome: PairingOutcome
        do {
            switch inner.kind {
            case .pairingRequest:
                outcome = try session!.handleRequest(inner, firstFetchedAt: firstFetched[recordName] ?? now,
                                                     now: now, list: list)
            case .pairingWithdrawal:
                outcome = session!.handleWithdrawal(inner, now: now)
            default:
                outcome = try session!.handlePeerMessage(inner, now: now, list: list)
            }
        } catch DeviceIdentityError.unusable {
            session?.close(.identityUnusable)
            throw DeviceIdentityError.unusable
        }
        return await finish(outcome, sessionID: current.qr.sessionID, record: recordName, permit: permit)
    }

    /// Commits an undo before the session that asked for it closes, so a
    /// failed removal leaves the message to be retried and the session able
    /// to undo again; then performs the remaining effects.
    private func finish(_ outcome: PairingOutcome, sessionID: PairingSessionID, record: String, permit: DeviceSendPermit) async -> Outcome {
        switch outcome {
        case .accepted(let effects):
            var remaining: [PairingEffect] = []
            for effect in effects {
                guard case .undo(let id, let pairingID) = effect else {
                    remaining.append(effect)
                    continue
                }
                let currentGeneration = session?.qr.sessionID == sessionID ? sessionGeneration : nil
                do {
                    guard let owner = identity.frozenCard else { return .busy }
                    if try await commit(.remove(id, pairingID: pairingID), permit: permit, undo: (owner, record)) == .applied {
                        pendingChecks = pendingChecks.filter { $0.value.pairingID != pairingID || $0.value.peer != id }
                    }
                } catch { return .busy }
                undoWindows.remove { $0.qr.sessionID == sessionID }
                if session?.qr.sessionID == sessionID {
                    session?.close(.undoneByPeer)
                } else if session == nil, currentGeneration == sessionGeneration {
                    expiredPhase = .ended(.undoneByPeer)
                }
            }
            if session?.qr.sessionID == sessionID, session?.endReason == nil || !remaining.isEmpty {
                await perform(remaining)
            }
            return .processed
        case .refused(let refusal, let authenticated):
            return .refused(refusal, authenticated: authenticated)
        case .held:
            return .held
        }
    }
}
