import AskKeyDevices
import AskKeyVault
import Foundation
import Network
import os

/// What checks an iCloud account that is not available again (#376): a
/// backoff after a temporary failure, a wake, a screen unlock, and a network
/// path that became satisfied. All of it runs only while the device services
/// exist and stops with them, so a Mac without an identity makes no account
/// check.
struct AccountRecheck {
    /// The first wait after a temporary failure; each later one doubles, up
    /// to `maximumDelay`.
    static let initialDelay: TimeInterval = 10
    static let maximumDelay: TimeInterval = 5 * 60

    var retryTask: Task<Void, Never>?
    var nextRetryDelay = initialDelay
    /// The re-check that is out; later triggers join it.
    var checkTask: Task<Void, Never>?
    /// Counts re-checks, so only the latest one clears `checkTask`.
    var checks = 0
    var networkTask: Task<Void, Never>?
}

extension DeviceCoordinator {
    // MARK: Account

    func accountMayHaveChanged() async {
        vault.deviceAccess.invalidateAccount()
        accountInvalidated()
        guard services != nil else { return }
        await refreshAccount()
        await refresh()
    }

    func accountInvalidated() {
        account = .unknown
        suspendRemoteApproval()
        syncPairing?.abandon()
        if pairing?.isActive == true {
            pairingGeneration += 1
            failPairing(.iCloudUnavailable)
        }
    }

    /// Asks CloudKit for the account and compares it with the one the list
    /// belongs to.
    func refreshAccount() async {
        guard let services, availability == .ready else { return }
        accountCheck = vault.deviceAccess.beginRecheck()
        let check = accountCheck
        let lifecycle = self.lifecycle
        let stored: DeviceInboxState
        do { stored = try environment.inboxState.load() }
        catch {
            suspendRemoteApproval()
            stopServices(remoteApprovalSuspended: true)
            storageUnavailable(error)
            return
        }
        let answer = await services.inbox.accountState(storedUserRecordName: services.listAccount, onAuthenticationFailure: vault.deviceAccess.accountProbeFailure(for: check))
        // A check that started earlier and answered later describes an older account.
        guard lifecycle == self.lifecycle, check == accountCheck, deviceStorageIsCurrent() else { return }
        await apply(answer, stored: stored, check: check)
    }

    func apply(_ answer: CloudKitAccountState, stored: DeviceInboxState, check: UInt64) async {
        guard let services else { return }
        let access = vault.deviceAccess
        var prepare: (String, DeviceSendPermit)?
        do {
            try access.serialized {
                guard access.isCurrentCheck(check) else { return }
                switch answer {
                case .available(let name), .accountChanged(let name):
                    let wasSuspended = (try? access.token()) == nil
                    if wasSuspended || services.listAccount != name { suspendRemoteApproval() }
                    if wasSuspended, pairing?.isActive == true, pairing != .preparing {
                        pairingGeneration += 1
                        failPairing(.iCloudUnavailable)
                    }
                    if try access.finishRecheck(check, account: name, verify: { try vault.adoptDeviceListAccount(name) }) {
                        services.listAccount = name
                        account = .available
                        prepare = (name, try access.permit())
                    } else {
                        if account != .accountChanged { environment.log(.accountChanged) }
                        account = .accountChanged
                    }
                case .noAccount, .restricted, .temporarilyUnavailable:
                    access.invalidateAccount(.accountUnavailable)
                    account = Self.status(of: answer)
                }
            }
        } catch {
            _ = deviceStorageIsCurrent(error)
            return
        }
        if let (name, permit) = prepare {
            await use(account: name, state: stored, check: check, permit: permit)
            guard self.services === services, access.isCurrentCheck(check), permit.isValid else { return }
            await services.messenger.reconcileDeliveryChecks(permit: permit)
            do {
                let devices = try await services.messenger.pairedDevices()
                guard self.services === services, access.isCurrentCheck(check), permit.isValid else { return }
                listedDevices = devices
                activateApproversIfNeeded()
            } catch {
                guard deviceStorageIsCurrent(error) else { return }
            }
        }
        guard self.services === services, check == accountCheck else { return }
        if prepare != nil, !access.isCurrentCheck(check) { return }
        if account != .available {
            suspendRemoteApproval()
            if pairing?.isActive == true { failPairing(.accountUnavailable(account)) }
        }
        publishRows()
        updateSync()
        accountCheckApplied()
    }

    /// Starts a fresh fetch in `name`'s inbox. A pairing session started under
    /// another account ends: its messages are in the other account.
    private func use(account name: String, state: DeviceInboxState, check: UInt64, permit: DeviceSendPermit) async {
        guard let services, services.messengerAccount != name, let backend = environment.backend else { return }
        if services.messengerAccount != nil, pairing?.isActive == true {
            let lifecycle = self.lifecycle
            await cancelPairing()
            // A newer account check may have switched the messenger, and a new
            // session started on it, while the cancellation was sent.
            guard lifecycle == self.lifecycle, check == accountCheck, permit.isValid,
                  self.services === services, services.messengerAccount != name else { return }
        }
        if state.pendingPublications != nil, services.listAccount == name {
            // QR secrets died with the old session. Rediscover its records through normal inbox validation.
            var rewind = state
            rewind.pendingPublications = nil
            rewind.inboxToken = nil
            try? permit.checked { try environment.inboxState.save(rewind) }
        }
        services.messenger = makeMessenger(identity: services.identity, registry: services.registry, inbox: services.inbox,
                                           clock: backend.clock, account: name)
        services.messengerAccount = name
        let lifecycle = self.lifecycle
        do {
            _ = try await services.inbox.prepareInbox(permit: permit)
        } catch {
            guard lifecycle == self.lifecycle else { return }
            environment.log(.inboxPreparationFailed)
        }
    }

    /// With the services: a network path that becomes satisfied re-checks an
    /// account that is not available.
    func startNetworkPathTrigger() {
        guard services != nil, accountRecheck.networkTask == nil else { return }
        let changes = environment.networkPathBecameSatisfied()
        accountRecheck.networkTask = Task { [weak self] in
            for await _ in changes {
                self?.recheckAccountIfUnavailable()
            }
        }
    }

    /// After every applied account check: a temporary failure is checked
    /// again after the backoff's next wait; any other answer ends the backoff.
    func accountCheckApplied() {
        guard account == .temporarilyUnavailable else { return endAccountRetry() }
        scheduleAccountRetryIfNeeded()
    }

    /// Schedules the backoff's next wait, at the interval it reached, while
    /// the account is temporarily unavailable and no wait is pending.
    private func scheduleAccountRetryIfNeeded() {
        guard account == .temporarilyUnavailable, services != nil, availability == .ready,
              accountRecheck.retryTask == nil else { return }
        let delay = accountRecheck.nextRetryDelay
        accountRecheck.nextRetryDelay = min(delay * 2, AccountRecheck.maximumDelay)
        let wait = environment.accountRetryWait
        let lifecycle = self.lifecycle
        accountRecheck.retryTask = Task { [weak self] in
            do {
                try await wait(delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, lifecycle == self.lifecycle else { return }
            self.accountRecheck.retryTask = nil
            await self.recheckAccountIfUnavailable()?.value
        }
    }

    private func endAccountRetry() {
        accountRecheck.retryTask?.cancel()
        accountRecheck.retryTask = nil
        accountRecheck.nextRetryDelay = AccountRecheck.initialDelay
    }

    /// A wake, a screen unlock, a satisfied network path or the backoff:
    /// checks the account while the services exist and it is not available,
    /// then activates the approvers and polls as an account change does.
    /// Joins the re-check already out.
    @discardableResult
    func recheckAccountIfUnavailable() -> Task<Void, Never>? {
        guard services != nil, availability == .ready, account != .available else { return nil }
        if let running = accountRecheck.checkTask { return running }
        accountRecheck.checks += 1
        let check = accountRecheck.checks
        let lifecycle = self.lifecycle
        let task = Task { [weak self] in
            await self?.accountMayHaveChanged()
            guard let self else { return }
            if self.accountRecheck.checks == check { self.accountRecheck.checkTask = nil }
            // A wait that ended while this check was out joined it after the
            // check had found that wait still pending, so nothing is scheduled.
            guard lifecycle == self.lifecycle else { return }
            self.scheduleAccountRetryIfNeeded()
        }
        accountRecheck.checkTask = task
        return task
    }

    /// The services stopped: ends the backoff, the re-check that is out and
    /// the network-path monitor.
    func stopAccountRecheck() {
        endAccountRetry()
        accountRecheck.checkTask?.cancel()
        accountRecheck.checkTask = nil
        accountRecheck.networkTask?.cancel()
        accountRecheck.networkTask = nil
    }
}

extension DeviceCoordinatorEnvironment {
    /// Yields each time the network path becomes satisfied after it was not.
    /// `NWPathMonitor` only reads the Mac's network state; it is cancelled
    /// when the stream ends.
    package static func networkPathBecameSatisfied() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            let wasSatisfied = OSAllocatedUnfairLock<Bool?>(initialState: nil)
            monitor.pathUpdateHandler = { path in
                let satisfied = path.status == .satisfied
                let became = wasSatisfied.withLock { previous in
                    defer { previous = satisfied }
                    return previous == false && satisfied
                }
                if became { continuation.yield() }
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "com.sudohg.askkey.network-path"))
        }
    }
}
