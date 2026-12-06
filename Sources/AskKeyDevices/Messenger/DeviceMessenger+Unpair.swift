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
    /// The list could not be read to check that the notice is still kept.
    case storageUnavailable
    /// A new pairing with the same device, or another account adopted by an empty list, replaced it.
    case superseded
    /// Eight unexpired notices were already kept, and a later removal's notice took the oldest one's place.
    case displaced
}

/// What became of one unpair notice (ADR 0014 → Revocation).
public enum UnpairNoticeEvent: Hashable, Sendable {
    case sent
    /// Kept with the list and tried again after later inbox passes.
    case deferred(UnpairNoticeProblem)
    /// Never sent, and not tried again.
    case abandoned(UnpairNoticeProblem)
}

/// What one pass over the kept unpair notices did.
public struct UnpairNoticeReport: Hashable, Sendable {
    /// One event per notice tried or given up, and per notice a removal displaced since the last pass.
    /// Log them; they name no peer.
    public var events: [UnpairNoticeEvent] = []
    /// The removed pairings whose notice went out.
    public var sent: Set<PairingID> = []
    /// CloudKit created at least one record, for a background push's result.
    public var createdRecord = false
    public init() {}
}

/// Removal and the unpair notices it owes. A removal keeps its notice with the list, in the same write,
/// until the notice goes out or its 30-day lifetime ends. The kept notice names only the removed
/// peer's card and pairing ID; it never admits the peer again, and its pairing stays revoked.
extension DeviceMessenger {
    /// Spacing of attempts after a failed one, unless CloudKit asks for longer.
    static let unpairRetryInterval: TimeInterval = 30

    /// Removes a paired device at once, ends any pairing session or delivery check with it, then sends it
    /// an unpair notice. The local removal holds whatever the notice's fate. A notice that cannot go out
    /// now is kept and retried by `sendOwedUnpairNotices`; a peer that never finished its upgrade cannot
    /// open one.
    @discardableResult
    public func removeDevice(_ id: DeviceID) async throws -> UnpairNoticeEvent {
        // End the sessions first, so that none can add the device back while
        // the list is being written.
        let traffic = try? upgradeAccess.permit()
        try upgradeAccess.revokePeer(id, latch: registry.latchRemoval)
        beginChangingPeer(id)
        defer { endChangingPeer(id) }
        let effects = endSessions(with: id)
        let now = clock.now()
        var removed: PairedDevice?
        var claimed: [PairingID] = []
        defer { for pairing in claimed { unpairSending.remove(pairing) } }
        var before = try await registry.list()
        while let entry = before.device(id) {
            // A retry must not send the kept notice while this removal sends it.
            if unpairSending.insert(entry.pairingID).inserted { claimed.append(entry.pairingID) }
            if try await commit(.removeNotifying(id, pairingID: entry.pairingID, at: now)) == .applied {
                removed = entry
                mayOweUnpairNotices = true
                noteDisplaced(from: before, removing: entry, at: now)
            }
            before = try await registry.list()
        }
        await perform(effects)
        guard let entry = removed else { throw DeviceMessengerError.unknownDevice }
        guard let notice = before.unpairNotices.first(where: { $0.pairingID == entry.pairingID }) else {
            return .abandoned(entry.unpairNoticeCard == nil ? .peerNotUpgraded : .superseded)
        }
        return await deliver(notice, traffic: traffic).event
    }

    /// Sends each kept notice that is due, under `caller` or the gate's current epoch, which opens only for
    /// the account the list is bound to. Apps start it after every inbox pass, whether or not its fetch
    /// succeeded, as its own task with at most one in flight, so a slow save holds back no inbox pass. A
    /// failed attempt waits `unpairRetryInterval`, or CloudKit's longer retry-after.
    public func sendOwedUnpairNotices(permit caller: DeviceSendPermit? = nil) async -> UnpairNoticeReport {
        var report = UnpairNoticeReport()
        report.events = Array(repeating: .abandoned(.displaced), count: displacedUnpairNotices)
        displacedUnpairNotices = 0
        let traffic: DeviceSendPermit?
        if let caller { traffic = caller.belongs(to: upgradeAccess) && caller.isValid ? caller : nil }
        else { traffic = try? upgradeAccess.permit() }
        guard let traffic else { return report }
        let list: PairedDeviceList
        do {
            list = try await registry.list()
        } catch {
            // Only while notices may be kept, so a list that stays unreadable does not log every pass.
            if mayOweUnpairNotices { report.events.append(.deferred(.storageUnavailable)) }
            return report
        }
        mayOweUnpairNotices = !list.unpairNotices.isEmpty
        for notice in list.unpairNotices {
            // Backoff holds only a live notice, so the first pass after expiry forgets it.
            let now = clock.now()
            guard notice.expiresAt <= now || unpairRetryAt[notice.pairingID].map({ $0 <= now }) ?? true,
                  unpairSending.insert(notice.pairingID).inserted else { continue }
            let (event, created) = await deliver(notice, traffic: traffic)
            unpairSending.remove(notice.pairingID)
            report.events.append(event)
            if event == .sent { report.sent.insert(notice.pairingID) }
            report.createdRecord = report.createdRecord || created
        }
        return report
    }

    /// A removal's write keeps at most eight notices and gives up expired ones first; an unexpired one it
    /// had to give up is reported by the next pass.
    private func noteDisplaced(from before: PairedDeviceList, removing entry: PairedDevice, at now: Date) {
        guard before.unpairNotices.count >= PairedDeviceList.maximumCount, entry.unpairNoticeCard != nil else { return }
        let unexpired = before.unpairNotices.filter {
            $0.expiresAt > now && $0.deviceID != entry.deviceID && $0.pairingID != entry.pairingID
        }
        if unexpired.count >= PairedDeviceList.maximumCount { displacedUnpairNotices += 1 }
    }

    /// Seals the notice to the kept card and sends it with a removal permit of `traffic`'s epoch that holds,
    /// under the gate lock at submission, only while the list still keeps this exact notice and its sealed
    /// deadline has not passed. The wire lifetime never exceeds a notice's, even after the clock was set back.
    /// A sent or expired notice is forgotten in a write under `traffic`.
    private func deliver(_ notice: PendingUnpairNotice, traffic: DeviceSendPermit?) async -> (event: UnpairNoticeEvent, created: Bool) {
        let now = clock.now()
        guard notice.expiresAt > now else { return (await expire(notice, traffic: traffic), false) }
        do {
            guard try isOwed(notice) else { return (.abandoned(.superseded), false) }
        } catch {
            return (.deferred(.storageUnavailable), false)
        }
        // After a relaunch nothing in memory says the removed pairing is revoked.
        upgradeAccess.markRemoved(notice.pairingID)
        let expiry = min(notice.expiresAt, now.addingTimeInterval(MessageKind.unpairNoticeLifetime))
        let deadline = UnixTime.seconds(expiry), registry = self.registry, clock = self.clock
        guard let traffic, let permit = try? traffic.removalNotice(for: notice.pairingID, stillOwed: {
            // Membership first; the deadline last, right before the hand-off.
            guard try registry.storedList().unpairNotices.contains(notice) else { return false }
            return UnixTime.seconds(clock.now()) < deadline
        }) else { return (await failure(of: notice, permit: nil, traffic: traffic), false) }
        let sealed: MessageCodec.Sealed
        do {
            sealed = try seal(.unpairNotice, PairingIDPayload(pairingID: notice.pairingID).encoded, to: notice.card,
                              expiresAt: expiry, now: now)
        } catch {
            unpairRetryAt[notice.pairingID] = now.addingTimeInterval(Self.unpairRetryInterval)
            return (.deferred(.sealFailed), false)
        }
        let created: Bool
        do {
            created = try await transport.sendCreatingRecord(sealed.envelope, permit: permit)
        } catch {
            var wait = Self.unpairRetryInterval
            if case DeviceTransportError.rateLimited(let after?) = error { wait = max(wait, after) }
            unpairRetryAt[notice.pairingID] = clock.now().addingTimeInterval(wait)
            return (await failure(of: notice, permit: permit, traffic: traffic), false)
        }
        unpairRetryAt[notice.pairingID] = nil
        await forget(notice, traffic: traffic)
        return (.sent, created)
    }

    /// Why a notice did not go out: its lifetime ended, a successful read shows it is no longer kept, or
    /// traffic or the send failed.
    private func failure(of notice: PendingUnpairNotice, permit: DeviceSendPermit?, traffic: DeviceSendPermit?) async -> UnpairNoticeEvent {
        if notice.expiresAt <= clock.now() { return await expire(notice, traffic: traffic) }
        guard let owed = try? isOwed(notice) else { return .deferred(.storageUnavailable) }
        if !owed { return .abandoned(.superseded) }
        return .deferred(permit?.isValid == true ? .sendFailed : .trafficClosed)
    }

    private func expire(_ notice: PendingUnpairNotice, traffic: DeviceSendPermit?) async -> UnpairNoticeEvent {
        unpairRetryAt[notice.pairingID] = nil
        await forget(notice, traffic: traffic)
        return .abandoned(.expired)
    }

    /// Throws when the list cannot be read.
    private func isOwed(_ notice: PendingUnpairNotice) throws -> Bool {
        try registry.storedList().unpairNotices.contains(notice)
    }

    /// Only under a permit of the epoch that sent it, and only the exact notice. A failed or refused write
    /// keeps the notice; a later pass sends it again, which the peer refuses harmlessly.
    private func forget(_ notice: PendingUnpairNotice, traffic: DeviceSendPermit?) async {
        guard let traffic, traffic.isValid else { return }
        _ = try? await registry.apply(.forgetUnpairNotice(notice), permit: traffic)
    }
}
