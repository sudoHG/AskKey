import Foundation

/// Why an unpair notice did not go out. Logged as is: it names no device, pairing or account.
public enum UnpairNoticeProblem: String, Hashable, Sendable {
    /// Device traffic was closed (account check, account or storage problem, services stopping).
    case trafficClosed
    /// The removed entry never finished its upgrade, so its peer cannot open a notice.
    case peerNotUpgraded
    /// The notice could not be sealed, for example because a key was not available.
    case sealFailed
    /// The transport did not save it, for example because the network or CloudKit failed.
    case sendFailed
    /// Its lifetime ended before it could be sent.
    case expired
}

/// What became of one unpair notice (ADR 0014 → Revocation).
public enum UnpairNoticeEvent: Hashable, Sendable {
    case sent
    /// Kept with the list and tried again on later inbox passes.
    case deferred(UnpairNoticeProblem)
    /// Never sent, and not tried again.
    case abandoned(UnpairNoticeProblem)
}

/// Removal and the unpair notices it owes. A removal keeps its notice with the list, in the same write,
/// until the notice goes out or its 30-day lifetime ends. The kept notice names only the removed
/// peer's card and pairing ID; it never admits the peer again, and its pairing stays revoked.
extension DeviceMessenger {
    /// Spacing of attempts after a failed one, unless CloudKit asks for longer.
    static let unpairRetryInterval: TimeInterval = 30

    /// Removes a paired device at once, ends any pairing session or delivery check with it, then sends it
    /// an unpair notice. The local removal holds whatever the notice's fate. A notice that cannot go out
    /// now is kept and retried by later polls; a peer that never finished its upgrade cannot open one.
    @discardableResult
    public func removeDevice(_ id: DeviceID) async throws -> UnpairNoticeEvent {
        // End the sessions first, so that none can add the device back while
        // the list is being written.
        let traffic = try? upgradeAccess.permit()
        try upgradeAccess.revokePeer(id, latch: registry.latchRemoval)
        beginChangingPeer(id)
        defer { endChangingPeer(id) }
        let effects = endSessions(with: id)
        let expiry = UnixTime.date(UnixTime.seconds(clock.now().addingTimeInterval(MessageKind.unpairNoticeLifetime)))
        var removed: PairedDevice?
        var claimed: [PairingID] = []
        defer { for pairing in claimed { unpairSending.remove(pairing) } }
        while let entry = try await registry.list().device(id) {
            // A poll must not send the kept notice while this removal sends it.
            if unpairSending.insert(entry.pairingID).inserted { claimed.append(entry.pairingID) }
            if try await commit(.removeNotifying(id, pairingID: entry.pairingID, expiresAt: expiry)) == .applied { removed = entry }
        }
        await perform(effects)
        guard let entry = removed else { throw DeviceMessengerError.unknownDevice }
        guard let card = entry.unpairNoticeCard else { return .abandoned(.peerNotUpgraded) }
        return await deliver(PendingUnpairNotice(card: card, pairingID: entry.pairingID, expiresAt: expiry), traffic: traffic)
    }

    /// Sends each kept notice again under the gate's current epoch, which is open only for the account the
    /// list is bound to. A failed attempt waits `unpairRetryInterval`, or CloudKit's retry-after.
    func retryUnpairNotices() async -> [(pairing: PairingID, event: UnpairNoticeEvent)] {
        guard let traffic = try? upgradeAccess.permit(), let list = try? await registry.list() else { return [] }
        var results: [(pairing: PairingID, event: UnpairNoticeEvent)] = []
        for notice in list.unpairNotices {
            guard unpairRetryAt[notice.pairingID].map({ $0 <= clock.now() }) ?? true,
                  unpairSending.insert(notice.pairingID).inserted else { continue }
            let event = await deliver(notice, traffic: traffic)
            unpairSending.remove(notice.pairingID)
            results.append((notice.pairingID, event))
        }
        return results
    }

    /// Seals the notice to the kept card with its original expiry and sends it with a removal permit of
    /// `traffic`'s epoch. A sent or expired notice is forgotten.
    private func deliver(_ notice: PendingUnpairNotice, traffic: DeviceSendPermit?) async -> UnpairNoticeEvent {
        let now = clock.now()
        guard notice.expiresAt > now else {
            unpairRetryAt[notice.pairingID] = nil
            await forget(notice)
            return .abandoned(.expired)
        }
        // After a relaunch nothing in memory says the removed pairing is revoked.
        upgradeAccess.revoke(notice.pairingID)
        guard let traffic, let permit = try? traffic.removalNotice(for: notice.pairingID) else { return .deferred(.trafficClosed) }
        let sealed: MessageCodec.Sealed
        do {
            sealed = try seal(.unpairNotice, PairingIDPayload(pairingID: notice.pairingID).encoded, to: notice.card,
                              expiresAt: notice.expiresAt, now: now)
        } catch {
            unpairRetryAt[notice.pairingID] = now.addingTimeInterval(Self.unpairRetryInterval)
            return .deferred(.sealFailed)
        }
        do {
            try await transport.send(sealed.envelope, permit: permit)
        } catch {
            var wait = Self.unpairRetryInterval
            if case DeviceTransportError.rateLimited(let after?) = error { wait = max(wait, after) }
            unpairRetryAt[notice.pairingID] = clock.now().addingTimeInterval(wait)
            return .deferred(permit.isValid ? .sendFailed : .trafficClosed)
        }
        unpairRetryAt[notice.pairingID] = nil
        await forget(notice)
        return .sent
    }

    /// A failed write keeps the notice; a later poll sends it again, which the peer refuses harmlessly.
    private func forget(_ notice: PendingUnpairNotice) async {
        _ = try? await registry.apply(.forgetUnpairNotice(notice.pairingID))
    }
}
