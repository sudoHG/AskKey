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
    let backend: FakeDeviceServicesBackend
    let devices: DeviceCoordinator

    /// The flows of this Mac. One that is not there fails the command at once, and not after its time.
    var join: SyncEnrollmentJoin { get throws { try required(devices.syncJoin, or: .noSync) } }
    var enrollment: SyncEnrollmentMember { get throws { try required(devices.enrollment, or: .noSync) } }
    var pairing: SyncEnrollmentPairing { get throws { try required(devices.syncPairing, or: .noPairing) } }

    /// A new library in `folder`. With its own paths the Vault keeps `device-inbox.json` there too, and not in the one library
    /// directory of the process, which is the App's. Its device services never wait longer than `interval` between two looks.
    init(beside app: FakeDeviceServicesBackend, on server: InMemorySyncServer, in folder: URL, interval: TimeInterval) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let vault = Vault(paths: VaultBootstrapPaths(directory: folder.appendingPathComponent("library", isDirectory: true)),
                          keyStore: AppPolicyMemoryStore(),
                          fileDeliveryManager: try .configured(rootURL: folder.appendingPathComponent("deliveries", isDirectory: true)))
        self.vault = vault
        try vault.unlock()
        let backend = FakeDeviceServicesBackend(transport: app.transport, clock: app.clock, account: app.accountState)
        self.backend = backend
        backend.sync(with: server, as: Self.device)
        devices = DeviceCoordinator(environment: DeviceCoordinatorEnvironment(
            vault: vault, backend: backend, inboxState: VaultDeviceInboxStateStore(vault: vault),
            authenticate: { _, _ in .authenticated(.allow) },
            isManagementSessionActive: { vault.hasActiveManagementSession },
            displayName: { Self.displayName },
            sleep: { try await Task.sleep(for: .seconds(min($0, interval))) }))
        try openManagement()
        try E2ESyncScenario.createCredentials(in: vault, isSecondMac: true)
        devices.start()
    }

    private func required<T>(_ flow: T?, or error: E2EDeviceScenarioError) throws -> T {
        guard let flow else { throw error }
        return flow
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
