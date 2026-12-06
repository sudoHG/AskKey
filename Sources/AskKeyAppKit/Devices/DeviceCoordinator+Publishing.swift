import AskKeyDevices
import AskKeyVault
import Foundation

extension DeviceCoordinator {
    /// Keeps the token after a fully processed poll, with its account.
    func saveToken(_ token: InboxChangeToken, account: String) {
        guard var state = try? environment.inboxState.load(),
              state.inboxToken != token.data || state.tokenAccount != account else { return }
        state.inboxToken = token.data
        state.tokenAccount = account
        try? environment.inboxState.save(state)
    }

    // MARK: Publishing

    /// Reads the list and the pairing phase from the messenger and publishes them.
    func publish() async {
        guard let services else { return }
        let lifecycle = self.lifecycle
        let messenger = services.messenger
        let list: PairedDeviceList?
        do {
            list = try await services.registry.list()
        } catch DeviceStorageError.listRefused {
            guard lifecycle == self.lifecycle else { return }
            _ = deviceStorageIsCurrent(DeviceStorageError.listRefused)
            return
        } catch {
            guard lifecycle == self.lifecycle, deviceStorageIsCurrent(error) else { return }
            list = nil
        }
        let phase = await messenger.pairingPhase
        guard lifecycle == self.lifecycle, deviceStorageIsCurrent() else { return }
        if let list {
            owedUnpairNotices = Set(list.unpairNotices.map(\.pairingID))
            noteRepairing(in: list)
            listedDevices = list.devices
            unreachableDevices = unreachableDevices.filter { id in list.device(id) != nil }
            reconcileActiveApprovers(with: list.devices)
            publishRows()
        }
        if services.messenger === messenger { applyPairingPhase(phase) }
        if let paired = deliveryCheckAfterPairing {
            deliveryCheckAfterPairing = nil
            await sendDeliveryCheck(to: paired)
        }
    }

    /// Polls every 30 seconds while an existing pairing waits for its automatic
    /// upgrade, or a removal's unpair notice waits to be sent, and the account is
    /// available. Every row update decides again, so an account that returns
    /// after a check restarts it without a fetch.
    private func scheduleUpgradePoll() {
        guard environment.automaticPolling, services != nil, account == .available,
              PairedDeviceList.needsUpgradePoll(listedDevices, on: .macOS) || !owedUnpairNotices.isEmpty else {
            upgradePollTask?.cancel()
            upgradePollTask = nil
            return
        }
        guard upgradePollTask == nil else { return }
        let sleep = environment.sleep
        upgradePollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleep(30) } catch { return }
                guard !Task.isCancelled, let self else { return }
                await self.refresh()
            }
        }
    }

    /// Logs each step an existing pairing's automatic upgrade took, by phase only.
    func logUpgradeProgress(from previous: [PairedDevice]) {
        for entry in listedDevices {
            guard let before = previous.first(where: { $0.deviceID == entry.deviceID && $0.pairingID == entry.pairingID }),
                  before.phase != entry.phase else { continue }
            environment.log(.upgradePhaseChanged(from: before.phase, to: entry.phase))
        }
    }

    func publishRows() {
        scheduleDeliveryExpiry()
        scheduleUpgradePoll()
        let reachable = account == .available
        devices = listedDevices.map { device in
            let reachability: DeviceReachability
            if !reachable || unreachableDevices.contains(device.deviceID) {
                reachability = .unreachable
            } else if let reached = device.lastReachedAt {
                reachability = .reached(at: reached)
            } else {
                reachability = .notReachedYet
            }
            return PairedDeviceRow(id: device.deviceID, pairingID: device.pairingID, displayName: device.displayName,
                                   platform: device.platform, pairedAt: device.pairedAt,
                                   lastDeliveryCheck: device.lastDeliveryCheck, reachability: reachability,
                                   isApprover: device.activeApprover, phase: device.phase)
        }
    }
}
