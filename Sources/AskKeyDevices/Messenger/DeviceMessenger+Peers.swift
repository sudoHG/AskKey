import Foundation

extension DeviceMessenger {
    public func pairedDevices() async throws -> [PairedDevice] {
        try await registry.list().devices
    }

    /// Sends a delivery check to a paired device. Its reply, accepted within
    /// the check's 10-minute lifetime, marks the device as reached; without
    /// one the check is recorded as unanswered. Returns the check's message ID.
    @discardableResult
    public func sendDeliveryCheck(to id: DeviceID) async throws -> MessageID {
        let epoch = try upgradeAccess.token()
        guard let entry = try await registry.list().device(id) else { throw DeviceMessengerError.unknownDevice }
        let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch, pairing: entry.pairingID)
        let now = clock.now()
        let sealed = try seal(.deliveryCheck, PairingIDPayload(pairingID: entry.pairingID).encoded, to: entry.card,
                              lifetime: MessageKind.deliveryCheckLifetime, now: now)
        let messageID = sealed.inner.messageID
        let check = PendingCheck(permit: permit, messageID: messageID, peer: id, pairingID: entry.pairingID,
                                 sentAt: UnixTime.date(UnixTime.seconds(now)), expiresAt: sealed.envelope.expiresAt)
        pendingChecks[messageID] = check
        try await registry.apply(.recordDeliveryCheck(id, pairingID: entry.pairingID, messageID: messageID,
                                                      result: .pending(sentAt: check.sentAt)), permit: permit)
        do {
            try await transport.send(sealed.envelope, permit: permit)
        } catch {
            if (try? await registry.apply(.recordDeliveryCheck(id, pairingID: entry.pairingID, messageID: messageID,
                                                               result: .noReply(sentAt: check.sentAt)), permit: permit)) != nil {
                pendingChecks[messageID] = nil
            }
            throw error
        }
        return messageID
    }

    /// Run on a timer and when the Mac reopens the account, even if it has stopped polling.
    package func reconcileDeliveryChecks(permit: DeviceSendPermit) async {
        guard permit.belongs(to: upgradeAccess), permit.isValid else { return }
        if adoptedChecksEpoch != permit.epoch {
            guard let list = try? await registry.list(), permit.isValid else { return }
            if adoptedChecksEpoch != permit.epoch { adoptChecks(from: list, epoch: permit.epoch) }
        }
        let now = clock.now()
        for (id, check) in pendingChecks where check.expiresAt <= now {
            let written = try? await registry.apply(.recordDeliveryCheck(check.peer, pairingID: check.pairingID,
                                                                         messageID: check.messageID, result: .noReply(sentAt: check.sentAt)),
                                                    permit: check.permit)
            if written != nil || !check.permit.isValid, pendingChecks[id]?.permit === check.permit {
                pendingChecks[id] = nil
            }
        }
    }

    private func adoptChecks(from list: PairedDeviceList, epoch: UInt64) {
        adoptedChecksEpoch = epoch
        let earlier = pendingChecks
        pendingChecks = earlier.filter { $0.value.permit.isValid }
        for device in list.devices {
            guard case .pending(let sentAt) = device.lastDeliveryCheck, !upgradeAccess.isRevoked(device.pairingID) else { continue }
            // Only an outstanding check sent by this messenger can accept a reply.
            // Use a local timer key for a check that survived a process restart.
            let id = earlier.first { _, check in
                check.messageID == device.pendingCheckID && check.peer == device.deviceID
                    && check.pairingID == device.pairingID && check.sentAt == sentAt
            }?.key ?? .random()
            guard pendingChecks[id] == nil else { continue }
            let fresh = DeviceSendPermit(access: upgradeAccess, epoch: epoch, pairing: device.pairingID)
            pendingChecks[id] = PendingCheck(permit: fresh, messageID: device.pendingCheckID, peer: device.deviceID,
                                             pairingID: device.pairingID, sentAt: sentAt,
                                             expiresAt: sentAt.addingTimeInterval(MessageKind.deliveryCheckLifetime))
        }
    }

    /// Removes a paired device at once, ends any pairing session or delivery
    /// check with it, then sends it an unpair notice. Returns whether the
    /// notice was sent; the local removal holds either way.
    @discardableResult
    public func removeDevice(_ id: DeviceID) async throws -> Bool {
        // End the sessions first, so that none can add the device back while
        // the list is being written.
        let noticePermit = try? upgradeAccess.permit()
        try upgradeAccess.revokePeer(id, latch: registry.latchRemoval)
        beginChangingPeer(id)
        defer { endChangingPeer(id) }
        let effects = endSessions(with: id)
        dropChecks(for: id)
        var removed: PairedDevice?
        while let entry = try await registry.list().device(id) {
            if try await commit(.remove(id, pairingID: entry.pairingID)) == .applied { removed = entry }
        }
        await perform(effects)
        guard let entry = removed else { throw DeviceMessengerError.unknownDevice }
        guard entry.card.isHybrid || entry.phase == .committing else { return false }
        do {
            let sealed = try seal(.unpairNotice, PairingIDPayload(pairingID: entry.pairingID).encoded, to: entry.unpairCard(),
                                  lifetime: MessageKind.unpairNoticeLifetime, now: clock.now())
            guard let noticePermit else { return false }
            try await transport.send(sealed.envelope, permit: noticePermit.removalNotice(for: entry.pairingID))
            return noticePermit.isValid
        } catch {
            return false
        }
    }

    func beginChangingPeer(_ id: DeviceID) {
        changingPeers[id, default: 0] += 1
        sendPermits.removeValue(forKey: id)?.invalidate()
    }

    func endChangingPeer(_ id: DeviceID) {
        changingPeers[id, default: 1] -= 1
        if changingPeers[id] == 0 { changingPeers[id] = nil }
    }

    public func renameDevice(_ id: DeviceID, to displayName: String) async throws {
        guard let entry = try await registry.list().device(id),
              try await registry.apply(.rename(id, pairingID: entry.pairingID, displayName: displayName)) == .applied else {
            throw DeviceMessengerError.unknownDevice
        }
    }

    func seal(_ kind: MessageKind, _ payload: Data, to card: DeviceCard, lifetime: TimeInterval,
              now: Date) throws -> MessageCodec.Sealed {
        let sentAt = UnixTime.seconds(now)
        return try MessageCodec.seal(kind: kind, payload: payload, identity: identity, to: card,
                                     scope: Data(payload.prefix(16)), preSharedKey: nil, sentAt: sentAt,
                                     expiresAt: sentAt + Int64(lifetime))
    }
}
