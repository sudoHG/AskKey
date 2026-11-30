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
