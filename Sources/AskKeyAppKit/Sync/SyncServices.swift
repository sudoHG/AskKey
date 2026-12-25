import AskKeyDevices
import AskKeyVault
import Foundation

/// What credential sync does on this Mac now (credential-sync spec → Mac App and copy). The views choose what to show, and
/// the copy is theirs. What only a person can end is here or in the status: another account than the library's in
/// `waiting`, this Mac's removal in `ended`, and, while it runs, `isOverQuota`, `needsNewerVersion` and a `fetchFailure`
/// of `zoneMissing` or `notResponding`.
enum SyncServicesState: Equatable, Sendable {
    /// Nobody knows yet: the App has just started, or this Mac's own vault is not open, as after a local erase.
    case undetermined
    /// This Mac's vault could not be prepared for sync (`askkey-0004-sync`), and works without it. The next start of the App
    /// tries again.
    case storageUnavailable
    /// This Mac is in no library.
    case noLibrary
    /// A founding or a join has begun, and nothing carries it on now.
    case unfinished
    /// This Mac left the library, was removed from it, or its identity was reset.
    case ended(SyncBindingPayload.State)
    /// What is stored about the library does not open, so nothing runs.
    case unreadable
    /// A member that does not sync now. `accountChanged`: another account than the library's is signed in. `unknown`: the
    /// account is being checked, a call that was cut off has not returned yet, the device services are closed
    /// (`DeviceCoordinator.availability`), or their backend has no transport for sync.
    case waiting(DeviceAccountStatus)
    /// It syncs. The status is nil until it was read, and while it cannot be.
    case running(SyncStatus?)
}

/// The one owner of credential sync on this Mac (credential-sync spec → Transport seam → Lifetime): it makes the
/// coordinator, its schedule and, through the backend, the transport, and ends them. They exist while this Mac is a member
/// of a library, the device services have its identity open, and the gate is open for the account that the library is bound
/// to. Without a library, it reads that no binding is stored, and does nothing else.
///
/// `DeviceCoordinator` calls `update` whenever one of these may have changed, and what runs is left alone if none has. A
/// stop takes effect at once and never waits: the gate has closed by then, or the binding has ended, so nothing that a
/// call still learns is written. What was stopped ends in a task of its own. Only once that has returned are the next ones
/// made, from what is committed then, and after asking again whether they may run.
@Observable
@MainActor
final class SyncServices {
    final class Running {
        let coordinator: SyncCoordinator
        let schedule: SyncSchedule
        let launch: Task<Void, Never>
        let binding: Data
        /// The opening of the gate that these were made under.
        let generation: UInt64

        init(_ coordinator: SyncCoordinator, _ schedule: SyncSchedule, binding: Data, generation: UInt64) {
            (self.coordinator, self.schedule, self.binding, self.generation) = (coordinator, schedule, binding, generation)
            launch = Task { await schedule.appLaunched() }
        }
    }

    private(set) var state = SyncServicesState.undetermined

    @ObservationIgnored private let vault: Vault
    @ObservationIgnored private let backend: any DeviceServicesBackend
    @ObservationIgnored private let log: @Sendable (DeviceServicesEvent) -> Void
    /// This Mac's own identity, while the device services have it open, and the account as they know it.
    @ObservationIgnored private var identity: (any DeviceIdentity)?
    @ObservationIgnored private var account = DeviceAccountStatus.unknown
    @ObservationIgnored private(set) var running: Running?
    /// What CloudKit or the network asked for holds for every coordinator of the binding, or closing and opening the gate
    /// would end the wait.
    @ObservationIgnored private var wait: (binding: Data, wait: SyncTransportWait)?
    /// What was stopped last, until it has ended.
    @ObservationIgnored private var ending: Task<Void, Never>?
    /// Compares what runs with what may run, one time after another while `isAsked`.
    @ObservationIgnored private var comparison: Task<Void, Never>?
    @ObservationIgnored private var isAsked = false
    @ObservationIgnored private var isStatusOld = false

    init(vault: Vault, backend: any DeviceServicesBackend, log: @escaping @Sendable (DeviceServicesEvent) -> Void) {
        (self.vault, self.backend, self.log) = (vault, backend, log)
    }

    // MARK: Starting and stopping

    /// The gate has closed or opened, an account check has ended, the binding is another one, or the device services have
    /// opened or cannot open. `identity` is this Mac's own, not the one wrapped for phone pairing.
    func update(identity: (any DeviceIdentity)?, account: DeviceAccountStatus) {
        (self.identity, self.account) = (identity, account)
        // The gate has closed since they were made, even if it is open again.
        if let running, running.generation != vault.deviceAccess.generation { stop() }
        compare()
    }

    /// The device services close, and have closed the gate: the App quits, a local erase or a reset begins, or the identity
    /// or its storage fails. The state is read again once the main actor is free, so after what an erase or a reset deletes.
    func close() {
        (identity, account) = (nil, .unknown)
        stop()
        compare()
    }

    /// Returns once nothing that was stopped runs any more.
    func ended() async { await ending?.value }

    private func stop() {
        guard let running else { return }
        self.running = nil
        state = .waiting(.unknown)
        // No other can still be ending: `running` was made only after that one had returned.
        ending = Task {
            await running.launch.value
            await running.schedule.stop()
            await running.coordinator.stop()
            ending = nil
            compare()
        }
    }

    private func compare() {
        isAsked = true
        guard comparison == nil else { return }
        comparison = Task {
            while isAsked {
                isAsked = false
                await compareOnce()
            }
            comparison = nil
        }
    }

    private func compareOnce() async {
        let stored = await Self.binding(in: vault)
        // Nothing suspends between this answer and a start.
        let answer = mayRun(stored)
        if let running {
            if case .binding(running.binding) = answer { return await readStatus(of: running) }
            stop()
        }
        switch answer {
        case .no(let reason): state = reason
        // What was stopped asks again once it has ended.
        case .binding where ending != nil: state = .waiting(.unknown)
        case .binding(let binding): start(binding)
        }
    }

    /// Off the main actor, because a pass of the coordinator that runs may hold the database. Opening the library again for
    /// management replaces the connection, and a read that meets that fails, so a database error counts only if another read
    /// a moment later fails too.
    private nonisolated static func binding(in vault: Vault) async -> Result<SyncBindingPayload?, any Error> {
        let answer = Result { try vault.requireReadableSyncBinding() }
        guard case .failure(let error) = answer, !(error is SyncStorageError || error is VaultError) else { return answer }
        try? await Task.sleep(for: .milliseconds(100))
        return Result { try vault.requireReadableSyncBinding() }
    }

    private enum Answer {
        case binding(Data)
        case no(SyncServicesState)
    }

    private func mayRun(_ stored: Result<SyncBindingPayload?, any Error>) -> Answer {
        let binding: SyncBindingPayload
        do {
            guard let found = try stored.get() else { return .no(.noLibrary) }
            binding = found
        } catch VaultError.vaultLocked {
            return .no(.undetermined)
        } catch SyncStorageError.unavailable {
            return .no(.storageUnavailable)
        } catch {
            return .no(.unreadable)
        }
        if let state = binding.state, binding.hasEnded { return .no(.ended(state)) }
        guard binding.isMember else { return .no(.unfinished) }
        guard let id = binding.id, let bound = binding.userRecordName else { return .no(.unreadable) }
        switch vault.deviceAccess.isVerified(account: bound) {
        case true?: return identity == nil ? .no(.waiting(.unknown)) : .binding(id)
        case false?: return .no(.waiting(.accountChanged))
        case nil: return .no(.waiting(account == .available ? .unknown : account))
        }
    }

    private func start(_ binding: Data) {
        // Read first: a gate that closes from here on makes it another one.
        let generation = vault.deviceAccess.generation
        guard let identity else { return }
        let wait = if let wait, wait.binding == binding { wait.wait } else { SyncTransportWait() }
        self.wait = (binding, wait)
        let made: SyncCoordinator?
        do {
            made = try SyncCoordinator(vault: vault, backend: backend, identity: identity, wait: wait)
        } catch {
            log(.syncStartFailed)
            state = .unreadable
            return
        }
        // Without a transport, or if the binding has ended since, which asks again.
        guard let coordinator = made else {
            state = .waiting(.unknown)
            return
        }
        let schedule = SyncSchedule(coordinator, vault: vault, clock: backend.clock) { [weak self] in
            Task { await self?.statusChanged() }
        }
        running = Running(coordinator, schedule, binding: binding, generation: generation)
        state = .running(nil)
        statusChanged()
    }

    // MARK: The status

    /// Reading it opens every stored row, so what comes while one is read shares the next. A fetch may also have ended the
    /// binding, which the comparison finds first.
    private func statusChanged() {
        isStatusOld = true
        compare()
    }

    private func readStatus(of running: Running) async {
        guard isStatusOld else { return }
        isStatusOld = false
        let status = try? await running.coordinator.status
        // A stop meanwhile has said something else.
        if self.running === running { state = .running(status) }
    }

    // MARK: Triggers

    /// Also when the screen was unlocked.
    func macWoke() { fetch { await $0.macWoke() } }
    func managementWindowOpened() { fetch { await $0.managementWindowOpened() } }
    func hintReceived() { fetch { await $0.syncHintReceived() } }

    /// While nothing runs there is nothing to ask: a start fetches by itself. What kept one from starting may be over.
    private func fetch(_ trigger: @escaping @Sendable (SyncSchedule) async -> Void) {
        guard let running else { return compare() }
        Task { [schedule = running.schedule] in await trigger(schedule) }
    }
}
