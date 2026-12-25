import AskKeyDevices
import AskKeyVault
import Foundation
import SystemConfiguration

/// What the device services depend on, so tests and the E2E App can supply
/// their own.
@MainActor
package struct DeviceCoordinatorEnvironment {
    package var vault: Vault
    /// Nil when this build has no CloudKit configured.
    package var backend: (any DeviceServicesBackend)?
    package var inboxState: any DeviceInboxStateStore
    /// System authentication for one pairing confirmation.
    package var authenticate: @MainActor (String, [String]) async -> ManagementAuthenticationResult
    /// Whether the person's management session is open in the App.
    package var isManagementSessionActive: @MainActor () -> Bool
    /// What the flows that change the recovery key need of the management window; nil without one.
    var recoveryKeyWindow: SyncRecoveryKeyFlows.Window?
    /// The name this Mac proposes to the iPhone.
    package var displayName: @MainActor () -> String
    package var log: @Sendable (DeviceServicesEvent) -> Void
    /// Runs the polling schedules; tests turn it off and poll explicitly.
    package var automaticPolling: Bool
    package var sleep: @Sendable (TimeInterval) async throws -> Void
    package var deliveryCheckWait: @Sendable (TimeInterval) async throws -> Void
    /// Whether the Mac's screen is unlocked; locked or unknown is false. It
    /// decides when a request goes to the approvers (ADR 0014).
    package var isScreenUnlocked: @MainActor () -> Bool
    /// When this App process started; nil uses the clock when the
    /// coordinator is created.
    package var launchTime: Date?
    /// Registers for remote notifications once this Mac has an identity.
    package var registerForRemoteNotifications: @MainActor () -> Void
    /// Unregisters when a local erase or an identity reset deletes the identity.
    package var unregisterForRemoteNotifications: @MainActor () -> Void
    package var processActivity: DeviceProcessActivity
    /// Waits before each re-check of a temporarily unavailable account (#376).
    package var accountRetryWait: @Sendable (TimeInterval) async throws -> Void
    /// Yields whenever the network path becomes satisfied. Started only with
    /// the device services and ended with them; it reads local state only.
    package var networkPathBecameSatisfied: @MainActor () -> AsyncStream<Void>

    package init(
        vault: Vault,
        backend: (any DeviceServicesBackend)?,
        inboxState: any DeviceInboxStateStore,
        authenticate: @escaping @MainActor (String, [String]) async -> ManagementAuthenticationResult,
        isManagementSessionActive: @escaping @MainActor () -> Bool,
        displayName: @escaping @MainActor () -> String = DeviceCoordinatorEnvironment.computerName,
        log: @escaping @Sendable (DeviceServicesEvent) -> Void = DeviceServicesEvent.systemLog,
        automaticPolling: Bool = true,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        deliveryCheckWait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        isScreenUnlocked: @escaping @MainActor () -> Bool = DeviceCoordinatorEnvironment.screenIsUnlocked,
        launchTime: Date? = nil,
        registerForRemoteNotifications: @escaping @MainActor () -> Void = {},
        unregisterForRemoteNotifications: @escaping @MainActor () -> Void = {},
        processActivity: DeviceProcessActivity = .system,
        accountRetryWait: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        networkPathBecameSatisfied: @escaping @MainActor () -> AsyncStream<Void> =
            DeviceCoordinatorEnvironment.networkPathBecameSatisfied
    ) {
        self.vault = vault
        self.backend = backend
        self.inboxState = inboxState
        self.authenticate = authenticate
        self.isManagementSessionActive = isManagementSessionActive
        self.displayName = displayName
        self.log = log
        self.automaticPolling = automaticPolling
        self.sleep = sleep
        self.deliveryCheckWait = deliveryCheckWait
        self.isScreenUnlocked = isScreenUnlocked
        self.launchTime = launchTime
        self.registerForRemoteNotifications = registerForRemoteNotifications
        self.unregisterForRemoteNotifications = unregisterForRemoteNotifications
        self.processActivity = processActivity
        self.accountRetryWait = accountRetryWait
        self.networkPathBecameSatisfied = networkPathBecameSatisfied
    }

    package static func computerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    package static func screenIsUnlocked() -> Bool {
        AgentApprovalScreenSession.current() == .unlocked
    }
}

/// One identity's open services. Confined to the main actor with the coordinator.
@MainActor
final class DeviceServices {
    let deviceID: DeviceID
    let identity: PairingAuthorizingIdentity
    /// The identity that `identity` wraps for phone pairing. It is for credential sync alone, which signs with it under
    /// consents of its own. Never give it to the messenger: its approval key would sign without asking anybody.
    let ownIdentity: any DeviceIdentity
    let inbox: any DeviceInbox
    let registry: PairedDeviceRegistry
    let storageGeneration: UInt64
    var messenger: DeviceMessenger
    var listAccount: String?
    /// The account the messenger polls after the first account check.
    var messengerAccount: String?

    init(identity: PairingAuthorizingIdentity, ownIdentity: any DeviceIdentity, inbox: any DeviceInbox,
         registry: PairedDeviceRegistry, messenger: DeviceMessenger, listAccount: String?, storageGeneration: UInt64) {
        deviceID = identity.deviceID
        self.identity = identity
        self.ownIdentity = ownIdentity
        self.inbox = inbox
        self.registry = registry
        self.storageGeneration = storageGeneration
        self.messenger = messenger
        self.listAccount = listAccount
    }
}

/// The Mac's device services (ADR 0013): it creates and restores the device
/// identity, runs pairing as the initiator, processes incoming messages at
/// launch, after a push hint and when Devices opens, runs delivery checks,
/// removes devices, follows the iCloud account, and publishes the state the
/// Devices section reads. It never exposes the pairing code.
@Observable
@MainActor
package final class DeviceCoordinator {
    static let pairingPollInterval: TimeInterval = 1
    static let deliveryPollInterval: TimeInterval = 2
    static let deliveryPollDuration: TimeInterval = 60
    /// ADR 0013 → Pairing, step 1: the session expires 5 minutes after the QR code.
    static let sessionExtension: TimeInterval = 5 * 60

    package internal(set) var availability: DeviceServicesAvailability
    /// Whether this Mac has its device identity and its services are open.
    package internal(set) var hasIdentity = false
    package internal(set) var account: DeviceAccountStatus = .unknown
    package internal(set) var devices: [PairedDeviceRow] = []
    package internal(set) var pairing: PairingSheetState?
    /// When the open pairing session ends whether or not it succeeded.
    package internal(set) var pairingExpiresAt: Date?
    package internal(set) var pairingFeedback: PairingFeedback?
    package internal(set) var isAuthenticatingPairing = false
    package internal(set) var lastIssue: DeviceActionIssue?
    package internal(set) var storageFailureMessage: String?

    /// Credential sync; nil in a build without CloudKit.
    package let sync: SyncServices?
    /// Adding another Mac from this one. Nil with `sync`.
    @ObservationIgnored package private(set) var enrollment: SyncEnrollmentMember?
    /// This Mac's join of a library, if there is one; nil like `sync`.
    @ObservationIgnored package private(set) lazy var syncJoin = sync.map { SyncEnrollmentJoin(self, sync: $0, clock: environment.backend!.clock) }
    /// Removing another Mac, and leaving the library. Nil like `sync`.
    @ObservationIgnored private(set) var syncRemoval: SyncRemoval?
    @ObservationIgnored private(set) var syncLeaving: SyncLeaving?
    /// Deleting the library from iCloud, and founding a new one once it is gone. Nil like `sync`.
    @ObservationIgnored private(set) var syncDeletion: SyncLibraryDeletion?
    @ObservationIgnored private(set) var syncStartOver: SyncStartOver?
    /// Creating, replacing and removing the recovery key, also with the Remove of a Mac (`SyncRemoval.replacing`). Nil like
    /// `sync`, and without a management window.
    @ObservationIgnored private(set) var syncRecoveryKeys: SyncRecoveryKeyFlows?
    /// The one open pairing session with another Mac, of either side (`EnrollmentPairing.swift`).
    package internal(set) var syncPairing: SyncEnrollmentPairing?
    /// The one open restore from iCloud (`RestoreFlow.swift`).
    var syncRestore: SyncRestoreFlow?

    @ObservationIgnored let environment: DeviceCoordinatorEnvironment
    @ObservationIgnored var services: DeviceServices?
    // Keep the retired transport across a failed local reset so deletion drains its saves.
    @ObservationIgnored var resetInbox: (any DeviceInbox)?
    @ObservationIgnored var removingResetInbox = false
    /// Changes whenever the services stop or are replaced, so work that
    /// awaited can tell.
    @ObservationIgnored var lifecycle = 0
    /// Changes whenever a pairing session starts or is left.
    @ObservationIgnored var pairingGeneration = 0
    @ObservationIgnored var expiryHold: SessionExpiryHold?
    @ObservationIgnored var pollTask: Task<Void, Never>?
    @ObservationIgnored var pollRequested = false
    @ObservationIgnored var pollGeneration = 0
    @ObservationIgnored var pairingPollTask: Task<Void, Never>?
    @ObservationIgnored var upgradePollTask: Task<Void, Never>?
    @ObservationIgnored var deliveryPollTask: Task<Void, Never>?
    @ObservationIgnored var deliveryPollDeadline: Date?
    @ObservationIgnored var deliveryExpiryTask: Task<Void, Never>?
    @ObservationIgnored var deliveryExpiry: Date?
    @ObservationIgnored var accountTask: Task<Void, Never>?
    @ObservationIgnored var launchTask: Task<Void, Never>?
    /// Devices whose inbox a send found missing, until they are reached again.
    @ObservationIgnored var unreachableDevices: Set<DeviceID> = []
    @ObservationIgnored var listedDevices: [PairedDevice] = [] {
        didSet { logUpgradeProgress(from: oldValue) }
    }
    /// Unpair notices still owed to removed devices, as last read, and the removal whose unsent notice
    /// `lastIssue` reports, which a later poll's successful retry clears. Services stopping and opening
    /// again for the same identity keep it; a reset or local erase clears it with the warning.
    @ObservationIgnored var owedUnpairNotices: Set<PairingID> = []
    @ObservationIgnored var untoldRemoval: (device: DeviceID, pairing: PairingID)?
    /// The running pass over kept unpair notices, at most one.
    @ObservationIgnored var unpairNoticeTask: Task<Void, Never>?
    @ObservationIgnored var unpairNoticeGeneration = 0
    /// The device a pairing just added, which gets a delivery check.
    @ObservationIgnored var deliveryCheckAfterPairing: DeviceID?
    /// The open system authentication prompt for the pairing confirmation;
    /// it is cancelled when the session ends or is left.
    @ObservationIgnored var pairingAuthentication: Task<ManagementAuthenticationResult, Never>?
    /// Changes with every account check, so only the latest one applies.
    @ObservationIgnored var accountCheck: UInt64 = 0
    @ObservationIgnored var accountRecheck = AccountRecheck()

    // MARK: Remote approval (ADR 0014)

    /// Requests that went to approvers, by Broker request ID, with when each
    /// was sent and delivered; nothing else about them.
    package internal(set) var remoteApprovals: [String: RemoteApprovalStatus] = [:]
    /// The last decision from an approver that moved a request out of pending.
    package internal(set) var lastRemoteDecision: RemoteAppliedDecision?
    @ObservationIgnored let launchTime: Date
    @ObservationIgnored var remoteRequests: [String: RemoteRequestTrack] = [:]
    @ObservationIgnored var closedMessages: [MessageID: PendingClosedMessage] = [:]
    @ObservationIgnored var remoteLoopTask: Task<Void, Never>?
    @ObservationIgnored var remoteLoopGeneration = 0
    /// Changes whenever the outstanding requests are dropped or forgotten.
    @ObservationIgnored var remoteStateGeneration = 0
    /// The state generation whose named fetch is out, if any.
    @ObservationIgnored var knownRecordFetchGeneration: Int?
    @ObservationIgnored var nextKnownRecordFetch: Date?
    /// CloudKit's retry-after, counted from its answer; push hints, unlocks
    /// and wakes never fetch before it.
    @ObservationIgnored var knownRecordBackoffUntil: Date?
    @ObservationIgnored var remoteActivity: AnyObject?
    /// Whether the Broker's active-approver set was loaded from the list for
    /// the current services and account.
    @ObservationIgnored var approversLoaded = false
    @ObservationIgnored var registeredForRemoteNotifications = false

    package init(environment: DeviceCoordinatorEnvironment) {
        self.environment = environment
        availability = environment.backend == nil ? .notConfigured : .loading
        launchTime = environment.launchTime ?? environment.backend?.clock.now() ?? Date()
        sync = environment.backend.map { SyncServices(vault: environment.vault, backend: $0, log: environment.log) }
        enrollment = sync.map { SyncEnrollmentMember(self, sync: $0) }
        syncRemoval = sync.map { SyncRemoval($0, environment) }
        syncLeaving = sync.map { SyncLeaving($0, environment) }
        syncDeletion = sync.map { SyncLibraryDeletion($0, environment) }
        syncStartOver = sync.map { SyncStartOver($0, environment) }
        if let sync, let window = environment.recoveryKeyWindow { syncRecoveryKeys = SyncRecoveryKeyFlows(sync, window: window) }
        let log = environment.log
        vault.deviceAccess.onGateChange { [weak self] change in
            switch change {
            case .closed(let reason): log(.gateClosed(reason))
            case .reopened: log(.gateReopened)
            }
            Task { @MainActor in self?.updateSync() }
        }
        vault.deviceAccess.onAuthenticationFailure { [weak self] epoch in
            Task { @MainActor in
                guard let self, self.vault.deviceAccess.generation == epoch else { return }
                self.accountInvalidated()
                await self.refreshAccount()
            }
        }
    }

    var vault: Vault { environment.vault }
    var now: Date { environment.backend?.clock.now() ?? Date() }

    // MARK: Lifecycle

    /// At launch: restores a stored identity, checks the account, prepares
    /// the inbox and processes incoming messages. A Mac without an identity
    /// makes no CloudKit request.
    package func start() {
        guard let backend = environment.backend, launchTask == nil else { return }
        let access = vault.deviceAccess
        let changes = backend.accountChanges { access.invalidateAccount(.accountChanged) }
        accountTask = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                self.accountInvalidated()
                Task { await self.refreshAccount(); await self.refresh() }
            }
        }
        launchTask = Task { [weak self] in
            await self?.launch()
        }
    }

    func launch() async {
        let isOpen = await openStoredServices()
        updateSync()
        guard isOpen else { return }
        await refreshAccount()
        await refresh()
    }

    /// App termination: stops every schedule.
    package func stop() {
        accountTask?.cancel()
        accountTask = nil
        stopServices()
    }

    /// A local erase is starting (ADR 0013 → Local erase): stops sessions,
    /// polling, delivery checks and pending callbacks, drops the keys and
    /// the list held in memory, and unregisters from pushes. The Vault
    /// already refuses every later write of these services. The inbox is
    /// deleted on a best-effort basis, without waiting for the network.
    package func stopForLocalErase() {
        let id = services?.deviceID
        let inbox = services?.inbox ?? resetInbox
        resetInbox = nil
        inbox?.retireInbox()
        stopServices()
        // The identity goes, and with it the notice the warning tracks.
        untoldRemoval = nil
        if lastIssue == .unpairNoticeNotSent { lastIssue = nil }
        unregisterForRemoteNotifications()
        if let inbox, let id { Task { await removeRetired(inbox, id: id) } }
        availability = environment.backend == nil ? .notConfigured : .ready
    }

    /// Ends the open services: every task, the pairing session's hold and
    /// authorization, and the identity and list in memory.
    func stopServices(remoteApprovalSuspended: Bool = false) {
        lifecycle += 1
        pairingGeneration += 1
        launchTask?.cancel()
        pollTask?.cancel()
        pollTask = nil
        pairingPollTask?.cancel()
        pairingPollTask = nil
        upgradePollTask?.cancel()
        upgradePollTask = nil
        deliveryPollTask?.cancel()
        deliveryPollTask = nil
        deliveryPollDeadline = nil
        deliveryExpiryTask?.cancel()
        deliveryExpiryTask = nil
        deliveryExpiry = nil
        pairingAuthentication?.cancel()
        pairingAuthentication = nil
        releaseExpiryHold()
        vault.endDevicePairingAuthorization()
        syncPairing?.abandon()
        syncRestore?.close()
        if !remoteApprovalSuspended { stopRemoteApproval() }
        stopAccountRecheck()
        vault.deviceAccess.invalidateAccount(.servicesStopped)
        sync?.close()
        services = nil
        syncJoin?.goOn()
        hasIdentity = false
        pairing = nil
        pairingExpiresAt = nil
        pairingFeedback = nil
        isAuthenticatingPairing = false
        account = .unknown
        listedDevices = []
        unpairNoticeTask = nil
        owedUnpairNotices = []
        unreachableDevices = []
        deliveryCheckAfterPairing = nil
        devices = []
    }

    /// The Devices section opened: re-reads the identity if it could not be
    /// opened before, checks the account and processes incoming messages.
    package func devicesOpened() async {
        guard environment.backend != nil else { return }
        if services == nil, availability != .identityUnusable { _ = await openStoredServices() }
        // The library may have been opened since the launch, for the first time ever.
        guard services != nil else { return updateSync() }
        await refreshAccount()
        await refresh()
    }

    /// A remote notification arrived. A hint for the sync library or for this
    /// Mac's inbox only makes it fetch; nothing in the notification is
    /// trusted or shown.
    package func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) {
        guard let backend = environment.backend else { return }
        if backend.isSyncPushHint(userInfo) {
            sync?.hintReceived()
            return
        }
        guard let services,
              backend.isPushHint(userInfo, for: services.deviceID) else { return }
        nextKnownRecordFetch = nil
        Task { [weak self] in
            await self?.refresh()
            await self?.remoteApprovalTick()
        }
    }

    // MARK: Services

    /// Restores the stored identity and opens its services. Returns whether
    /// they are open; otherwise `availability` says why.
    func openStoredServices() async -> Bool {
        guard !removingResetInbox else { return false }
        if services != nil { return true }
        guard let backend = environment.backend else { return false }
        let blobs: DeviceIdentityKeyBlobs?
        do {
            if let id = try vault.resumeDeviceReset() { try await removeResetInbox(id: id) }
            blobs = try vault.storedDeviceIdentityKeyBlobs(upgrade: backend.upgradeIdentity,
                                                          verify: { _ = try backend.restoreIdentity(from: $0) })
        } catch DeviceStorageError.incompleteIdentity, DeviceStorageError.identityRefused,
                DeviceIdentityError.unusable, DeviceIdentityError.secureEnclaveUnavailable {
            identityBecameUnusable()
            return false
        } catch DeviceStorageError.listRefused {
            availability = .listRefused
            return false
        } catch {
            storageUnavailable(error)
            return false
        }
        guard let blobs else {
            availability = .ready
            return false
        }
        let identity: any DeviceIdentity
        do {
            identity = try backend.restoreIdentity(from: blobs)
        } catch let error as DeviceIdentityError where [.authenticationCancelled, .authenticationUnavailable,
                                                         .authenticationFailed].contains(error) {
            storageUnavailable(error)
            return false
        } catch {
            // A blob that no longer restores, also on a Mac without a Secure
            // Enclave, leaves an identity that has to be reset.
            identityBecameUnusable()
            return false
        }
        return openServices(identity: identity, inbox: backend.makeInbox(for: DeviceID(messagePublicKey: identity.messagePublicKey)))
    }

    func openServices(identity base: any DeviceIdentity, inbox: any DeviceInbox) -> Bool {
        guard let backend = environment.backend else { return false }
        let registry: PairedDeviceRegistry
        let listAccount: String?
        let storageGeneration = vault.deviceAccess.storageGeneration
        do {
            registry = try vault.pairedDeviceRegistry()
            listAccount = try vault.storedPairedDeviceList().listAccount
        } catch {
            storageUnavailable(error)
            return false
        }
        let identity = PairingAuthorizingIdentity(base: base) { [weak self] _, reason in
            guard let self else { throw DeviceIdentityError.authenticationCancelled }
            try await self.authorizePairingSignature(reason: reason)
        }
        let messenger = makeMessenger(identity: identity, registry: registry, inbox: inbox, clock: backend.clock)
        services = DeviceServices(identity: identity, ownIdentity: base, inbox: inbox, registry: registry,
                                  messenger: messenger, listAccount: listAccount, storageGeneration: storageGeneration)
        lifecycle += 1
        hasIdentity = true
        availability = .ready
        storageFailureMessage = nil
        registerForRemoteNotificationsOnce()
        startNetworkPathTrigger()
        return true
    }

    func storageUnavailable(_ error: Error) {
        availability = .storageUnavailable
        storageFailureMessage = UserFacingCopy.message(for: error)
    }

    /// A stored key no longer works: stop polling and pairing, keep the
    /// services' inbox for the reset, and offer the reset.
    func identityBecameUnusable() {
        vault.deviceAccess.invalidateStorage()
        if let services { resetInbox = services.inbox }
        let wasPairing = pairing?.isActive == true
        suspendRemoteApproval()
        stopServices(remoteApprovalSuspended: true)
        if wasPairing { pairing = .ended(.identityUnusable) }
        environment.log(.identityUnusable)
        availability = .identityUnusable
    }

    // MARK: Polling

    /// Processes the inbox now, or joins the poll already running and makes
    /// it poll once more.
    package func refresh() async {
        if let running = pollTask {
            pollRequested = true
            await running.value
            return
        }
        pollGeneration += 1
        let generation = pollGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.pollRequested = false
                await self.pollOnce()
            } while self.pollRequested && !Task.isCancelled
            // Cleared with the last check, so a later refresh polls (#330).
            if self.pollGeneration == generation { self.pollTask = nil }
        }
        pollTask = task
        await task.value
    }

    func pollOnce() async {
        guard deviceStorageIsCurrent() else { return }
        guard let services, availability == .ready, account == .available, let account = services.messengerAccount else {
            await publish()
            return
        }
        guard let permit = try? vault.deviceAccess.permit() else {
            // The gate closed while the account still shows as available. Check the
            // account again instead of skipping every later poll in silence.
            environment.log(.pollSkippedGateClosed)
            accountInvalidated()
            recheckAccountIfUnavailable()
            await publish()
            return
        }
        let messenger = services.messenger
        let lifecycle = self.lifecycle
        do {
            let report = try await messenger.poll(permit: permit)
            let token = await messenger.inboxToken
            guard lifecycle == self.lifecycle else { return }
            if report.gateClosedBeforeFetch { environment.log(.pollSkippedGateClosed) }
            for refusal in report.refusals { environment.log(.messageRefused(refusal)) }
            if services.messenger === messenger, let token { try? permit.checked { saveToken(token, account: account) } }
        } catch DeviceIdentityError.unusable {
            guard lifecycle == self.lifecycle else { return }
            identityBecameUnusable()
        } catch DeviceTransportError.notAuthenticated {
            guard lifecycle == self.lifecycle, permit.invalidateFailingAccount() else { return }
            accountInvalidated()
            await refreshAccount()
        } catch {
            guard lifecycle == self.lifecycle else { return }
            environment.log(.pollFailed)
        }
        // Kept unpair notices go out after every pass, also one whose fetch failed, in their own task, so a
        // slow save holds back no later poll or publication (ADR 0014 → Revocation).
        if lifecycle == self.lifecycle, services.messenger === messenger, permit.isValid { startUnpairNotices(messenger, permit: permit) }
        await publish()
    }

}

/// The App's one coordinator, which the Devices section reads. The App
/// installs it at launch; it is nil in processes without device services.
@MainActor
package enum DeviceServicesHost {
    /// Views follow it, because the management window may be there first.
    @Observable
    @MainActor
    fileprivate final class Installed {
        var coordinator: DeviceCoordinator?
    }

    private static let installed = Installed()
    package static var coordinator: DeviceCoordinator? { installed.coordinator }

    enum Event {
        case push([AnyHashable: Any])
        case screenLock
        case unlockOrWake
        case managementWindowOpened
        case pendingRequestsChanged
    }

    static func receive(_ event: Event) {
        guard let coordinator else { return }
        switch event {
        case .push(let hint): coordinator.handleRemoteNotification(hint)
        case .screenLock: coordinator.screenDidLock()
        case .unlockOrWake: coordinator.screenDidUnlockOrWake()
        case .managementWindowOpened: coordinator.managementWindowDidOpen()
        case .pendingRequestsChanged: coordinator.approvalRequestsChanged()
        }
    }

    static func install(_ coordinator: DeviceCoordinator?) {
        installed.coordinator = coordinator
    }
}
