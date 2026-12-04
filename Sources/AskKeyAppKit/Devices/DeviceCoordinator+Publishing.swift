import AskKeyDevices
import AskKeyVault
import Foundation

extension DeviceCoordinator {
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
            availability = .listRefused
            list = nil
        } catch {
            list = nil
        }
        let phase = await messenger.pairingPhase
        guard lifecycle == self.lifecycle else { return }
        if let list {
            listedDevices = list.devices
            scheduleUpgradePoll()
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

    private func scheduleUpgradePoll() {
        guard environment.automaticPolling, account == .available, listedDevices.contains(where: { $0.phase != .active }) else {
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

    func publishRows() {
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
