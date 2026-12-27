import AskKeyDevices
import AskKeyVault
import Foundation

/// What credential sync does on this Mac now (credential-sync spec → Mac App and copy). The views choose what to show, and
/// the copy is theirs. What only a person can end is here or in the status: another account than the library's in
/// `waiting`, this Mac's removal in `ended`, and, while it runs, `isOverQuota`, `needsNewerVersion` and a `fetchFailure`
/// of `zoneMissing` or `notResponding`.
package enum SyncServicesState: Equatable, Sendable {
    /// Nobody knows yet: the App has just started, or this Mac's own vault is not open, as after a local erase.
    case undetermined
    /// This Mac's vault could not be prepared for sync (`askkey-0004-sync`), and works without it. The next start of the App
    /// tries again.
    case storageUnavailable
    /// This Mac is in no library.
    case noLibrary
    /// A founding (`Vault.unfinishedSyncFounding`) or a join has begun. A flow carries it on, or waits for the person.
    case unfinished
    /// This Mac left the library, was removed from it, or its identity was reset; or it was to join one, and was not added.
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

/// A flow cannot have the coordinator now. The state says why.
struct SyncUnavailable: Error, Equatable {
    let state: SyncServicesState
}

/// The one owner of credential sync on this Mac (credential-sync spec → Transport seam → Lifetime): it makes the
/// coordinator, its schedule and, through the backend, the transport, and ends them. They exist while this Mac is a member
/// of a library, the device services have its identity open, and the gate is open for the account that the library is bound
/// to. While a library is being founded or joined, the first step of that flow makes the coordinator, without a schedule
/// (`withCoordinator`). Without a library, it reads that no binding is stored, and does nothing else.
///
/// `DeviceCoordinator` calls `update` whenever one of these may have changed, and what runs is left alone if none has. A
/// stop takes effect at once and never waits: the gate has closed by then, or the binding has ended, so nothing that a
/// call still learns is written. What was stopped ends in a task of its own. Only once that has returned are the next ones
/// made, from what is committed then, and after asking again whether they may run.
///
/// The reader of a restore (`Restore.swift`) takes the place of the coordinator while this Mac is in no library, and ends in
/// the same way.
@Observable
@MainActor
package final class SyncServices {
    final class Running {
        let coordinator: SyncCoordinator
        let binding: Data
        /// The opening of the gate that this was made under.
        let generation: UInt64
        /// Both nil until this Mac is a member.
        private(set) var schedule: SyncSchedule?
        private(set) var launch: Task<Void, Never>?
        /// Something waits for the call that did not respond (`watch`).
        fileprivate var isWatched = false

        init(_ coordinator: SyncCoordinator, binding: Data, generation: UInt64) {
            (self.coordinator, self.binding, self.generation) = (coordinator, binding, generation)
        }

        func run(_ schedule: SyncSchedule) {
            self.schedule = schedule
            launch = Task { await schedule.appLaunched() }
        }
    }

    package private(set) var state = SyncServicesState.undetermined

    @ObservationIgnored let vault: Vault
    @ObservationIgnored private let backend: any DeviceServicesBackend
    @ObservationIgnored private let log: @Sendable (DeviceServicesEvent) -> Void
    /// This Mac's own identity, while the device services have it open, and the account as they know it.
    @ObservationIgnored private var identity: (any DeviceIdentity)?
    var card: DeviceCard? { identity?.frozenCard }
    @ObservationIgnored private var account = DeviceAccountStatus.unknown
    /// The user record name of the account that was available last. Ask the gate whether it still is.
    @ObservationIgnored private(set) var accountName: String?
    @ObservationIgnored private(set) var running: Running?
    @ObservationIgnored private(set) var reader: SyncRestoreReader?
    /// What CloudKit or the network asked for holds for every coordinator of the binding, or closing and opening the gate
    /// would end the wait.
    @ObservationIgnored private var wait: (binding: Data, wait: SyncTransportWait)?
    /// How many steps of flows have the coordinator now, or wait for it.
    @ObservationIgnored private var steps = 0
    /// What the last step of a founding came to (`Founding.swift`). It says nothing while none stands.
    var foundingProgress: SyncFoundingProgress?
    @ObservationIgnored var foundingSteps = 0
    /// The consents to the founding of this run, until it ends (`Founding.swift`).
    @ObservationIgnored var foundingGrants: [SyncSignatureGrant] = []
    /// How often a founding was given up. A consent that was still being given by then counts for nothing.
    @ObservationIgnored var foundingEnds = 0
    /// For the enrollment of another Mac (`EnrollmentMember.swift`), after each comparison.
    @ObservationIgnored var onCompare: (() async -> Void)?
    /// The same, when a fetch or a send may have changed what is known, or a call that did not respond has returned. It never
    /// comes from a step of `withCoordinator`: the enrollment answers it with such steps, and would go round in a circle.
    @ObservationIgnored var onStatusChange: (() -> Void)?
    /// For the flows that remove a Mac or leave: after each comparison, so also when a fetch, a send or the account may have
    /// changed what is known. Nothing waits for them (`tellNews`).
    @ObservationIgnored var onNews: [() async -> Void] = []
    @ObservationIgnored private var telling: Task<Void, Never>?
    @ObservationIgnored private var hasNews = false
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
    func update(identity: (any DeviceIdentity)?, account: DeviceAccountStatus, accountName: String?) {
        (self.identity, self.account, self.accountName) = (identity, account, accountName)
        // The gate has closed since they were made, even if it is open again.
        if let running, running.generation != vault.deviceAccess.generation { stop() }
        compare()
    }

    /// The device services close, and have closed the gate: the App quits, a local erase or a reset begins, or the identity
    /// or its storage fails. The state is read again once the main actor is free, so after what an erase or a reset deletes.
    func close() {
        (identity, account, accountName) = (nil, .unknown, nil)
        stop()
        stopReading()
        compare()
    }

    /// Returns once nothing that was stopped runs any more.
    func ended() async { await ending?.value }

    private func stop() {
        guard let running else { return }
        self.running = nil
        state = .waiting(.unknown)
        end {
            await running.launch?.value
            await running.schedule?.stop()
            await running.coordinator.stop()
        }
    }

    /// No other can still be ending: what ends now was made only after that one had returned.
    private func end(_ stop: @escaping @MainActor () async -> Void) {
        ending = Task {
            await stop()
            ending = nil
            compare()
        }
    }

    /// Until nothing ends any more. The comparison itself may stop what runs, for another binding say, and what follows starts
    /// only after its end.
    private func settle() async {
        repeat {
            while let ending { await ending.value }
            compare()
            // What ended just then has asked for another one, and only that one starts what follows.
            while let comparison { await comparison.value }
        } while ending != nil
    }

    /// A reader for the libraries of the account that is signed in, while this Mac is in none. Nothing else reads or sends
    /// until `stopReading`.
    func startReading() async throws -> SyncRestoreReader {
        await settle()
        switch state {
        case .noLibrary, .ended: break
        default: throw SyncUnavailable(state: state)
        }
        if let problem = accountProblem(accountName) { throw SyncUnavailable(state: .waiting(problem)) }
        guard reader == nil, let card, let accountName,
              let made = SyncRestoreReader(vault: vault, backend: backend, userRecordName: accountName, ownDevice: card.deviceID)
        else { throw SyncUnavailable(state: .waiting(.unknown)) }
        reader = made
        return made
    }

    /// It takes effect at once, like every stop, and what follows waits for its end.
    func stopReading() {
        guard let reader else { return }
        self.reader = nil
        end { await reader.stop() }
    }

    /// Hands the coordinator to a step of a flow that founds or joins a library, or that appends to it. There is one for
    /// all of them and for the schedule. Before this Mac is a member only such a step makes it. It then stays, because a wait
    /// that CloudKit asks for holds for the next step too, and gets its schedule once this Mac is one and no step runs. A step
    /// whose coordinator ends meanwhile throws, as its calls do.
    func withCoordinator<T>(_ step: @MainActor (SyncCoordinator) async throws -> T) async throws -> T {
        steps += 1
        defer {
            steps -= 1
            compare()
        }
        await settle()
        guard let running else { throw SyncUnavailable(state: state) }
        do { return try await step(running.coordinator) } catch let error as SyncTransportError
            where [.notResponding, .quotaExceeded, .zoneMissing, .accountUnavailable].contains(error) {
            // No fetch or send of the schedule may have met it, and then nobody else would read the status that says so.
            isStatusOld = true
            throw error
        }
    }

    func compare() {
        isAsked = true
        guard comparison == nil else { return }
        comparison = Task {
            while isAsked {
                isAsked = false
                await compareOnce()
                await onCompare?()
                tellNews()
            }
            comparison = nil
        }
    }

    /// Apart from the comparison, because every step of `withCoordinator` waits for that.
    private func tellNews() {
        hasNews = true
        guard telling == nil else { return }
        telling = Task {
            while hasNews {
                hasNews = false
                for tell in onNews { await tell() }
            }
            telling = nil
        }
    }

    private func compareOnce() async {
        let vault = vault, stored = await Self.stored { try vault.requireReadableSyncBinding() }
        // Nothing suspends between this answer and a start.
        let answer = mayRun(stored)
        if let running {
            if case .binding(running.binding, let isMember) = answer {
                guard isMember else { return }
                if running.schedule == nil {
                    // Not between the steps of the flow that made this Mac a member: the Add for which a library is founded
                    // goes at once, and not after the first uploads.
                    guard steps == 0 else { return }
                    schedule(running)
                }
                return await readStatus(of: running)
            }
            stop()
        }
        // A library is founded or joined since.
        if case .binding = answer { stopReading() }
        switch answer {
        case .no(let reason): state = reason
        // What was stopped asks again once it has ended.
        case .binding where ending != nil: state = .waiting(.unknown)
        case .binding(let binding, let isMember): start(binding, isMember: isMember)
        }
    }

    /// Off the main actor, because a pass of the coordinator that runs may hold the database. Opening the library again for
    /// management replaces the connection, and a read that meets that fails, so a database error counts only if another read
    /// a moment later fails too.
    nonisolated static func stored<T: Sendable>(_ read: @Sendable () throws -> T) async -> Result<T, any Error> {
        let answer = Result { try read() }
        guard case .failure(let error) = answer, !(error is SyncStorageError || error is VaultError) else { return answer }
        try? await Task.sleep(for: .milliseconds(100))
        return Result { try read() }
    }

    private enum Answer {
        case binding(Data, isMember: Bool)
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
        guard binding.isMember || steps > 0 || running != nil else { return .no(.unfinished) }
        guard let id = binding.id, let bound = binding.userRecordName else { return .no(.unreadable) }
        if let problem = accountProblem(bound) { return .no(.waiting(problem)) }
        return identity == nil ? .no(.waiting(.unknown)) : .binding(id, isMember: binding.isMember)
    }

    /// What a library in the account `bound` waits for; nil while the gate has verified exactly that one.
    func accountProblem(_ bound: String?) -> DeviceAccountStatus? {
        switch bound.flatMap({ vault.deviceAccess.isVerified(account: $0) }) {
        case true?: nil
        case false?: .accountChanged
        case nil: account == .available ? .unknown : account
        }
    }

    private func start(_ binding: Data, isMember: Bool) {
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
        let running = Running(coordinator, binding: binding, generation: generation)
        self.running = running
        state = .unfinished
        if isMember { schedule(running) }
    }

    /// From here on it syncs by itself: the first fetch is the engine's, and what is queued follows it.
    private func schedule(_ running: Running) {
        running.run(SyncSchedule(running.coordinator, vault: vault, clock: backend.clock) { [weak self] in
            Task { await self?.statusChanged() }
        })
        state = .running(nil)
        statusChanged()
    }

    // MARK: The status

    /// Reading it opens every stored row, so what comes while one is read shares the next. A fetch may also have ended the
    /// binding, which the comparison finds first.
    private func statusChanged() {
        isStatusOld = true
        compare()
        onStatusChange?()
    }

    /// After a write that changes what the status says, and nothing to fetch or send.
    func readStatusAgain() {
        isStatusOld = true
        compare()
    }

    private func readStatus(of running: Running) async {
        guard isStatusOld else { return }
        isStatusOld = false
        let status = try? await running.coordinator.status
        // A stop meanwhile has said something else.
        guard self.running === running else { return }
        state = .running(status)
        if status?.fetchFailure == .notResponding { watch(running) }
    }

    /// What the status says of a call that did not respond is over once that call returns, and nothing else would say so before
    /// the next fetch has ended.
    private func watch(_ running: Running) {
        guard !running.isWatched else { return }
        running.isWatched = true
        // The call may never return, so this keeps the transport alone, and nothing of a coordinator that is stopped meanwhile.
        Task { [weak self, weak running, transport = running.coordinator.transport] in
            await transport.stuckCallReturned()
            guard let self, let running, self.running === running else { return }
            await running.coordinator.noteReturnedCall()
            running.isWatched = false
            statusChanged()
        }
    }

    // MARK: Triggers

    /// Also when the screen was unlocked.
    func macWoke() { fetch { await $0.macWoke() } }
    func managementWindowOpened() { fetch { await $0.managementWindowOpened() } }
    func hintReceived() { fetch { await $0.syncHintReceived() } }

    /// While nothing runs there is nothing to ask: a start fetches by itself. What kept one from starting may be over.
    private func fetch(_ trigger: @escaping @Sendable (SyncSchedule) async -> Void) {
        guard let schedule = running?.schedule else { return compare() }
        Task { await trigger(schedule) }
    }
}
