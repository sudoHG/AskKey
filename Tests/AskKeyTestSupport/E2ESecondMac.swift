import AskKeyAppKit
import AskKeyDevices
import AskKeyDevicesTestSupport
import AskKeyVault
import Foundation

/// The other Mac of `E2ESyncScenario`, in the same process: the App's own device services over a library, keys and a
/// transport of its own. It has no window and no Broker, and `DeviceServicesHost` does not know it. The scenario plays its
/// person. Everything on it is synthetic.
@MainActor
final class E2ESecondMac {
    static let displayName = "Synthetic Mac"
    /// Both as `InMemorySyncServer` calls them.
    static let device = "second-mac", appDevice = "app"

    let vault: Vault
    let devices: DeviceCoordinator

    /// A new library in `folder`. With its own paths the Vault keeps `device-inbox.json` there too, and not in the one library
    /// directory of the process, which is the App's. While a pairing is open it fetches its inbox every `interval`.
    init(beside app: FakeDeviceServicesBackend, on server: InMemorySyncServer, in folder: URL, interval: TimeInterval) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let vault = Vault(paths: VaultBootstrapPaths(directory: folder.appendingPathComponent("library", isDirectory: true)),
                          keyStore: AppPolicyMemoryStore(),
                          fileDeliveryManager: try .configured(rootURL: folder.appendingPathComponent("deliveries", isDirectory: true)))
        self.vault = vault
        try vault.unlock()
        let backend = FakeDeviceServicesBackend(transport: app.transport, clock: app.clock, account: app.accountState)
        backend.sync(with: server, as: Self.device)
        devices = DeviceCoordinator(environment: DeviceCoordinatorEnvironment(
            vault: vault, backend: backend, inboxState: VaultDeviceInboxStateStore(vault: vault),
            authenticate: { _, _ in .authenticated(.allow) },
            isManagementSessionActive: { vault.hasActiveManagementSession },
            displayName: { Self.displayName },
            sleep: { _ in try await Task.sleep(for: .seconds(interval)) }))
        try openManagement()
        try E2ESyncScenario.createCredentials(in: vault, isSecondMac: true)
        devices.start()
    }

    /// Opens the management session if none is open: opening another one ends the consents that were given in the first.
    func openManagement() throws {
        if !vault.hasActiveManagementSession { try vault.beginManagementSession(using: .allow) }
    }
}

extension FakeDeviceServicesBackend {
    /// Its sync transports are those of the Mac `device` on `server`.
    func sync(with server: InMemorySyncServer, as device: String) {
        syncTransport = { state in
            let transport = InMemorySyncTransport(server: server, device: device, state: state?.data)
            // CKSyncEngine does.
            transport.leavesOutOwnSaves = true
            return transport
        }
    }
}
