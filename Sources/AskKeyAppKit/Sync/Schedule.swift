import AskKeyDevices
import AskKeyVault
import Foundation

/// When a member fetches (credential-sync spec → Sending → Schedule): one method for each trigger, which the App calls,
/// and a fetch five minutes after the last one ended. One fetch runs at a time. A trigger that meets one is answered by
/// it, except for a hint, which may be about a change that it did not see. Every wait is on the coordinator's clock.
///
/// CloudKit's retry-after holds every fetch back, and so does a short wait after the network was not there, whichever
/// call met it (`SyncTransportWait`). A trigger in between is answered at its end. What a fetch leaves to send goes in the
/// cycle after it (`SendCycle.swift`).
actor SyncSchedule {
    static let interval: TimeInterval = 5 * 60
    static let hintInterval: TimeInterval = 10

    let coordinator: SyncCoordinator
    private let vault: Vault
    let clock: any DeviceClock
    /// Called when the coordinator may have another status to give: after each fetch that ran, whether or not it threw, after
    /// each batch and each send cycle, and after each local change. Reading the status is the listener's to do.
    let onStatusChange: @Sendable () -> Void

    private typealias Fetch = (fetch: Task<Void, any Error>, isBeforeSend: Bool)
    private var running: Fetch?
    var isFetching: Bool { running != nil }
    private var timer: Task<Void, Never>?
    /// When the next fetch starts, unless a trigger comes first.
    private(set) var next: Date?
    /// The earliest time that a trigger asks for.
    private var wanted: Date?
    /// The earliest time that something to send asks for. A fetch for that alone is one before a send.
    private var wantedToSend: Date?
    private var hasHint = false
    /// When the last fetch that answered a hint started.
    private var lastHinted: Date?
    private var lastEnded: Date?
    private(set) var isStopped = false
    /// The send cycle that runs, whether it is to go round once more, and whether a change of this Mac's waits for one
    /// (`SendCycle.swift`).
    var cycle: Task<Void, Never>?
    var sendsAgain = false
    var hasChange = false

    init(_ coordinator: SyncCoordinator, vault: Vault, clock: any DeviceClock, onStatusChange: @escaping @Sendable () -> Void = {}) {
        (self.coordinator, self.vault, self.clock, self.onStatusChange) = (coordinator, vault, clock, onStatusChange)
    }

    // MARK: Triggers

    /// The App has started, and the coordinator runs. From here on the automatic purges of a member come here too, and so
    /// does every change to send.
    func appLaunched() {
        vault.onSyncChange { [weak self] in Task { await self?.localChange() } }
        vault.onSyncPurge { [weak self] in Task { await self?.purgeDue() } }
        fetchNow()
    }

    func macWoke() { fetchNow() }
    func screenUnlocked() { fetchNow() }
    func managementWindowOpened() { fetchNow() }

    /// Another device says that something changed. At most one fetch every ten seconds answers hints.
    func syncHintReceived() {
        hasHint = true
        let now = clock.now()
        want(at: max(now, lastHinted.map { $0 + Self.hintInterval } ?? now))
    }

    /// Returns once a fetch has ended, applied or not (`SyncCoordinator.isApplied`), and throws why it failed, or why none
    /// may start yet. That is the one that runs, or else a new one. A fetch that runs may have read past a change that is
    /// in CloudKit by now, which harms no send: the server checks its change tag. It never waits longer than the standard
    /// deadline: while a fetch runs that was given more, it throws `timedOut` at once.
    func fetchBeforeSend() async throws {
        guard !isStopped else { throw SyncTransportError.cancelled }
        if let running {
            guard await !isSlow(running) else { throw SyncTransportError.timedOut }
            return try await running.fetch.value
        }
        try coordinator.wait.check(at: clock.now())
        try await start(beforeSend: true).value
    }

    /// An automatic purge is due on this member. It deletes for good, and no server checks it, so only a fetch that
    /// starts after this call will do: one that runs already may have read past a restoration. Every purge that waits for
    /// that one shares the next. None waits for a fetch that was given longer than the standard deadline; the purge is due
    /// again in an hour.
    func purgeDue() async {
        if let running {
            guard await !isSlow(running) else { return }
            _ = await running.fetch.result
        }
        do {
            try await fetchBeforeSend()
            guard !isStopped else { return }
            try await coordinator.purgeRecycled()
        } catch {}
    }

    /// Ends every wait. A fetch or a send that runs is the coordinator's to stop, afterwards.
    func stop() {
        isStopped = true
        timer?.cancel()
        (timer, next) = (nil, nil)
    }

    // MARK: One fetch at a time

    /// Whether the fetch that runs was given longer than the standard deadline.
    private func isSlow(_ running: Fetch) async -> Bool {
        let limit = await coordinator.fetchLimit
        return !running.isBeforeSend && limit != SyncTransportDeadline.standard
    }

    private func fetchNow() {
        if running == nil { want(at: clock.now()) }
    }

    func want(at time: Date, beforeSend: Bool = false) {
        if beforeSend { wantedToSend = min(wantedToSend ?? time, time) } else { wanted = min(wanted ?? time, time) }
        plan()
    }

    /// When the next scheduled fetch is due.
    private var scheduled: Date? { [wanted, lastEnded.map { $0 + Self.interval }].compactMap { $0 }.min() }

    /// Sets the timer for the next fetch; while one runs, that one's end does it.
    private func plan() {
        timer?.cancel()
        (timer, next) = (nil, nil)
        guard !isStopped, running == nil, var due = [scheduled, wantedToSend].compactMap({ $0 }).min() else { return }
        due = max(due, coordinator.wait.end ?? due)
        next = due
        timer = Task { [clock, weak self] in
            do { try await clock.sleep(until: due) } catch { return }
            await self?.fire()
        }
    }

    private func fire() {
        // A cancel after the sleep has returned does not show as its error.
        guard !Task.isCancelled, !isStopped, running == nil else { return }
        _ = start(beforeSend: scheduled.map { clock.now() < $0 } ?? true)
    }

    func start(beforeSend: Bool) -> Task<Void, any Error> {
        timer?.cancel()
        (timer, next, wanted, wantedToSend) = (nil, nil, nil, nil)
        if hasHint { (lastHinted, hasHint) = (clock.now(), false) }
        let fetch = Task { try await self.fetch(beforeSend: beforeSend) }
        running = (fetch, beforeSend)
        return fetch
    }

    private func fetch(beforeSend: Bool) async throws {
        defer {
            (running, lastEnded) = (nil, clock.now())
            plan()
        }
        do {
            try await coordinator.refresh(beforeSend: beforeSend)
            onStatusChange()
            startSending()
        } catch let held as SyncHeldBack {
            // It never started, so what asked for it is still to be answered.
            if beforeSend { wantedToSend = clock.now() } else { wanted = clock.now() }
            throw held.reason
        } catch {
            // It may have read everything all the same: this can be why the items could not be applied.
            onStatusChange()
            retryChange()
            throw error
        }
    }
}
