import AskKeyDevices
import AskKeyVault
import Foundation

/// Delivery checks, renaming, removal and the identity reset.
extension DeviceCoordinator {
    /// Sends a delivery check, after pairing and on request, then polls every
    /// two seconds for up to a minute; a later reply within the check's
    /// 10-minute lifetime still counts. A device stays "not reached yet"
    /// until the first reply.
    package func sendDeliveryCheck(to id: DeviceID) async {
        guard let services, availability == .ready else { return }
        let lifecycle = self.lifecycle
        lastIssue = nil
        do {
            try await services.messenger.sendDeliveryCheck(to: id)
            guard lifecycle == self.lifecycle else { return }
            unreachableDevices.remove(id)
        } catch DeviceTransportError.recipientUnreachable {
            guard lifecycle == self.lifecycle else { return }
            unreachableDevices.insert(id)
            lastIssue = .deliveryCheckFailed
        } catch DeviceIdentityError.unusable {
            guard lifecycle == self.lifecycle else { return }
            identityBecameUnusable()
        } catch DeviceMessengerError.unknownDevice {
            guard lifecycle == self.lifecycle else { return }
            lastIssue = .deviceNotFound
        } catch {
            guard lifecycle == self.lifecycle else { return }
            lastIssue = .deliveryCheckFailed
        }
        await publish()
        startDeliveryPolling()
    }

    func startDeliveryPolling() {
        deliveryPollDeadline = now.addingTimeInterval(Self.deliveryPollDuration)
        guard environment.automaticPolling, deliveryPollTask == nil else { return }
        let sleep = environment.sleep
        deliveryPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await sleep(Self.deliveryPollInterval)
                guard let self, !Task.isCancelled, let deadline = self.deliveryPollDeadline, self.now < deadline else { break }
                await self.refresh()
            }
            self?.deliveryPollTask = nil
        }
    }

    /// Wake once for the earliest stored check. Reconcile locally even after
    /// the one-minute CloudKit polling period ends.
    func scheduleDeliveryExpiry() {
        let deadline = account == .available ? listedDevices.compactMap { device -> Date? in
            guard case .pending(let sentAt) = device.lastDeliveryCheck,
                  !vault.deviceAccess.isRevoked(device.pairingID) else { return nil }
            return sentAt.addingTimeInterval(MessageKind.deliveryCheckLifetime)
        }.min() : nil
        guard deadline != deliveryExpiry else { return }
        deliveryExpiryTask?.cancel()
        deliveryExpiryTask = nil
        deliveryExpiry = deadline
        guard let deadline else { return }
        let wait = environment.deliveryCheckWait
        // Back off briefly if a previous attempt to persist an overdue result failed.
        let remaining = deadline.timeIntervalSince(now)
        let delay = remaining > 0 ? remaining : 1
        deliveryExpiryTask = Task { [weak self] in
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            deliveryExpiry = nil
            deliveryExpiryTask = nil
            guard let services, let permit = try? vault.deviceAccess.permit() else { return }
            await services.messenger.reconcileDeliveryChecks(permit: permit)
            do {
                let devices = try await services.messenger.pairedDevices()
                guard self.services === services, permit.isValid else { return }
                listedDevices = devices
                publishRows()
            } catch {
                guard self.services === services, permit.isValid, deviceStorageIsCurrent(error) else { return }
                scheduleDeliveryExpiry()
            }
        }
    }

    /// Renames a device, in the management session. A rename prepared
    /// against a row whose entry was removed or paired again since is dropped.
    @discardableResult
    package func renameDevice(_ row: PairedDeviceRow, to displayName: String) async -> Bool {
        guard let services else { return false }
        guard managementSessionIsOpen() else {
            lastIssue = .managementRequired
            return false
        }
        lastIssue = nil
        let outcome: PairedDeviceChangeOutcome
        do {
            outcome = try await services.registry.apply(.rename(row.id, pairingID: row.pairingID, displayName: displayName))
        } catch {
            environment.log(.renameFailed(AppKeyStoreLog.summary(of: error)))
            lastIssue = .actionFailed
            await publish()
            return false
        }
        if outcome == .dropped { lastIssue = .deviceNotFound }
        await publish()
        return outcome == .applied
    }

    /// Removes a device at once, in the management session: from then on its
    /// messages are refused, any pairing session or delivery check with it
    /// ends, and it gets an unpair notice. Removal only reduces trust, so it
    /// needs no fresh authentication.
    @discardableResult
    package func removeDevice(_ id: DeviceID) async -> Bool {
        guard let services else { return false }
        guard managementSessionIsOpen() else {
            lastIssue = .managementRequired
            return false
        }
        let lifecycle = self.lifecycle
        lastIssue = nil
        var removed = false
        do {
            let entry = listedDevices.first(where: { $0.deviceID == id })
            if let entry { deviceWillBeRemoved(entry) }
            let notice = try await services.messenger.removeDevice(id)
            removed = true
            if notice != .sent { environment.log(.unpairNotice(notice)) }
            if lifecycle == self.lifecycle {
                // Every outcome that shows the issue is tracked, so pairing the device again clears it.
                untoldRemoval = notice == .sent ? nil : entry.map { ($0.deviceID, $0.pairingID) }
                if notice != .sent { lastIssue = .unpairNoticeNotSent }
            }
        } catch DeviceMessengerError.unknownDevice {
            if lifecycle == self.lifecycle { lastIssue = .deviceNotFound }
        } catch DeviceIdentityError.unusable {
            // The device is off the list; only the notice could not be signed.
            removed = true
            if lifecycle == self.lifecycle { identityBecameUnusable() }
        } catch {
            environment.log(.removalFailed(AppKeyStoreLog.summary(of: error)))
            if lifecycle == self.lifecycle { lastIssue = .actionFailed }
        }
        guard lifecycle == self.lifecycle else { return removed }
        unreachableDevices.remove(id)
        await publish()
        return removed
    }

    /// Starts a pass over the kept unpair notices unless one is running. When it ends it logs what became
    /// of them, clears the issue of a removal whose notice went out, and publishes the list again.
    func startUnpairNotices(_ messenger: DeviceMessenger, permit: DeviceSendPermit) {
        guard unpairNoticeTask == nil else { return }
        unpairNoticeGeneration += 1
        let generation = unpairNoticeGeneration, lifecycle = self.lifecycle
        unpairNoticeTask = Task { [weak self] in
            let report = await messenger.sendOwedUnpairNotices(permit: permit)
            guard let self else { return }
            if self.unpairNoticeGeneration == generation { self.unpairNoticeTask = nil }
            guard lifecycle == self.lifecycle else { return }
            self.noteUnpairNotices(report)
            if !report.events.isEmpty { await self.publish() }
        }
    }

    /// Logs what became of kept unpair notices. Once the notice of the removal `lastIssue` reports goes
    /// out, the issue clears.
    func noteUnpairNotices(_ report: UnpairNoticeReport) {
        for event in report.events { environment.log(.unpairNotice(event)) }
        if let untold = untoldRemoval, report.sent.contains(untold.pairing) { clearUntoldRemoval() }
    }

    /// Pairing the same device again supersedes the kept notice, and removing "this Mac on that device"
    /// would now remove the new pairing, so the issue clears.
    func noteRepairing(in list: PairedDeviceList) {
        guard let untold = untoldRemoval,
              list.devices.contains(where: { $0.deviceID == untold.device && $0.pairingID != untold.pairing }) else { return }
        clearUntoldRemoval()
    }

    private func clearUntoldRemoval() {
        untoldRemoval = nil
        if lastIssue == .unpairNoticeNotSent { lastIssue = nil }
    }

    /// The one action an unusable identity or a refused list offers: deletes
    /// the keys, list and inbox state locally, unregisters from pushes, then
    /// attempts to remove the old inbox within a bounded wait, so the person can
    /// pair again. Needs the management session.
    @discardableResult
    package func resetIdentity() async -> Bool {
        // The services have closed already, and a call of sync's that still runs ends first. Everything below asks for the
        // state after that wait, in which another reset or an erase may have come.
        await sync?.ended()
        guard !removingResetInbox, availability == .identityUnusable || availability == .listRefused else { return false }
        guard managementSessionIsOpen() else {
            lastIssue = .managementRequired
            return false
        }
        if let inbox = services?.inbox { resetInbox = inbox }
        resetInbox?.retireInbox()
        // No approver keeps authority once the reset begins (ADR 0014).
        vault.approvalRequests.removeAllActiveApprovers()
        stopServices()
        let oldID: DeviceID?
        do {
            oldID = try vault.resetDeviceIdentity()
        } catch {
            storageUnavailable(error)
            return false
        }
        unregisterForRemoteNotifications()
        lastIssue = nil
        untoldRemoval = nil
        storageFailureMessage = nil
        do { try await removeResetInbox(id: oldID) }
        catch { storageUnavailable(error); return false }
        availability = .ready
        return true
    }

    func removeRetired(_ inbox: any DeviceInbox, id: DeviceID) async {
        let check = vault.deviceAccess.beginRecheck()
        guard let probe = environment.backend?.makeInbox(for: id) else { return }
        let vault = self.vault
        await inbox.removeInboxBestEffort {
            guard case .available = await probe.accountState(storedUserRecordName: nil, onAuthenticationFailure: vault.deviceAccess.accountProbeFailure(for: check)) else { return nil }
            return try? vault.deviceAccess.removalPermit(for: id, check: check) { try vault.deviceItemsWereErased() }
        }
    }

    func removeResetInbox(id: DeviceID?) async throws {
        removingResetInbox = true
        defer { removingResetInbox = false }
        let oldInbox = resetInbox ?? id.flatMap { environment.backend?.makeInbox(for: $0) }
        resetInbox = nil
        oldInbox?.retireInbox()
        if let oldInbox, let id { await removeRetired(oldInbox, id: id) }
        if let id { try vault.finishInboxRemoval(for: id) }
    }
}
