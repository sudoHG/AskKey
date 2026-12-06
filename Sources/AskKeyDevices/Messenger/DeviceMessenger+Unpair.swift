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

    /// Sends each kept notice that is due, after every inbox pass whether or not its fetch succeeded, under
    /// `caller` or the gate's current epoch, which opens only for the account the list is bound to. A
    /// failed attempt waits `unpairRetryInterval`, or CloudKit's longer retry-after.
    public func sendOwedUnpairNotices(permit caller: DeviceSendPermit? = nil) async -> UnpairNoticeReport {
        var report = UnpairNoticeReport()
        report.events = Array(repeating: .abandoned(.displaced), count: displacedUnpairNotices)
        displacedUnpairNotices = 0
        let traffic: DeviceSendPermit?
        if let caller { traffic = caller.belongs(to: upgradeAccess) && caller.isValid ? caller : nil }
        else { traffic = try? upgradeAccess.permit() }
        guard let traffic, let list = try? await registry.list() else { return report }
        for notice in list.unpairNotices {
            guard unpairRetryAt[notice.pairingID].map({ $0 <= clock.now() }) ?? true,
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

    /// Seals the notice to the kept card and sends it with a removal permit of `traffic`'s epoch that holds
    /// only while the list still keeps this exact notice. A sent or expired notice is forgotten. The wire
    /// lifetime never exceeds a notice's, even after the clock was set back.
    private func deliver(_ notice: PendingUnpairNotice, traffic: DeviceSendPermit?) async -> (event: UnpairNoticeEvent, created: Bool) {
        let now = clock.now()
        guard notice.expiresAt > now else {
            unpairRetryAt[notice.pairingID] = nil
            await forget(notice)
            return (.abandoned(.expired), false)
        }
        guard isOwed(notice) else { return (.abandoned(.superseded), false) }
        // After a relaunch nothing in memory says the removed pairing is revoked.
        upgradeAccess.revoke(notice.pairingID)
        let registry = self.registry
        guard let traffic, let permit = try? traffic.removalNotice(for: notice.pairingID, stillOwed: {
            try registry.storedList().unpairNotices.contains(notice)
        }) else { return (.deferred(.trafficClosed), false) }
        let expiry = min(notice.expiresAt, now.addingTimeInterval(MessageKind.unpairNoticeLifetime))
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
            if !isOwed(notice) { return (.abandoned(.superseded), false) }
            return (.deferred(permit.isValid ? .sendFailed : .trafficClosed), false)
        }
        unpairRetryAt[notice.pairingID] = nil
        await forget(notice)
        return (.sent, created)
    }

    private func isOwed(_ notice: PendingUnpairNotice) -> Bool {
        (try? registry.storedList().unpairNotices.contains(notice)) == true
    }

    /// A failed write keeps the notice; a later pass sends it again, which the peer refuses harmlessly.
    private func forget(_ notice: PendingUnpairNotice) async {
        _ = try? await registry.apply(.forgetUnpairNotice(notice.pairingID))
    }
}
