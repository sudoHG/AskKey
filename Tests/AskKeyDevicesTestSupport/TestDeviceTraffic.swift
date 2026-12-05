import AskKeyDevices

public extension DeviceUpgradeAccess {
    convenience init(enabled: Bool) {
        self.init()
        if enabled { finishRecheck(beginRecheck(), account: "synthetic-account") { true } }
    }
}

/// Standalone transport fixtures represent an already verified synthetic account.
public extension DeviceTransport {
    func send(_ envelope: DeviceEnvelope) async throws {
        try await send(envelope, permit: DeviceUpgradeAccess(enabled: true).permit())
    }

    func deleteMessages(_ names: [String], from device: DeviceID) async throws {
        try await deleteMessages(names, from: device, permit: DeviceUpgradeAccess(enabled: true).permit())
    }

    func fetchInboxChanges(of device: DeviceID, since token: InboxChangeToken?) async throws -> InboxChanges {
        try await fetchInboxChanges(of: device, since: token, permit: DeviceUpgradeAccess(enabled: true).permit())
    }
}

public extension NamedInboxFetching {
    func fetchMessages(named names: [String], from device: DeviceID) async throws -> NamedInboxFetch {
        try await fetchMessages(named: names, from: device, permit: DeviceUpgradeAccess(enabled: true).permit())
    }
}

public extension CloudKitDeviceTransport {
    func prepareInbox() async throws -> InboxPreparation {
        try await prepareInbox(permit: DeviceUpgradeAccess(enabled: true).permit())
    }

    func removeInbox() async throws {
        let access = DeviceUpgradeAccess()
        try await removeInbox(permit: access.removalPermit(for: deviceID, check: access.beginRecheck()) { true })
    }

    func removeInboxBestEffort(timeout: Duration) async {
        let access = DeviceUpgradeAccess()
        await removeInboxBestEffort(timeout: timeout) {
            try? access.removalPermit(for: self.deviceID, check: access.beginRecheck()) { true }
        }
    }
}

public extension DeviceUpgradeAccess {
    func setAvailable(_ available: Bool) {
        if available { finishRecheck(beginRecheck(), account: "synthetic-account") { true } }
        else { invalidateAccount() }
    }
}
