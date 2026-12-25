import AskKeyDevices
import AskKeyVault
import Foundation
import os

/// The merge with the library that has added this Mac (credential-sync spec → Joining and the merge plan). `goOn` reads the
/// library for its plan, which needs nobody, and shows it. The person confirms it (`merge`), and with the commit this Mac is
/// a member. Until then nothing here has changed.
extension SyncEnrollmentJoin {
    /// Once no scan has allowed a plan for this long, the state says whose changes are missing.
    static let missingWait: TimeInterval = 10 * 60
    /// The longest wait between two scans that allow no plan.
    nonisolated static let longestWait: TimeInterval = 10 * 60
    /// An edit on another Mac moves no tip, so a plan is read anew if it is as old as this when the person opens it.
    static let planAge: TimeInterval = 60 * 60

    /// What this run of the App knows of the library that this Mac is to merge with.
    struct Library {
        var plan: SyncMergePlan?
        /// The plan that the person has seen last, once it is no longer on screen.
        var reviewed: SyncMergeDigests?
        /// Since when no scan has allowed a plan, and the Mac whose changes are missing.
        var missing: (since: Date, from: String)?
        /// The heads that the plan waits for, as the last scan had them.
        var heads: SyncHeadMarks = [:]
        /// One of those is in a format that only an update reads.
        var needsUpdate = false
        /// The last Merge has failed in a way that this version may not get over.
        var hasFailed = false
    }

    /// The Merge that the person has confirmed, until it has ended.
    @MainActor
    final class Merge {
        /// Taken back, or its management session is over. Asked under the gate lock too.
        nonisolated let isOver = OSAllocatedUnfairLock(initialState: false)
        var run: Task<Void, any Error>?

        /// From here on no commit begins, and what is still asked or read for one ends.
        func end() {
            isOver.withLock { $0 = true }
            run?.cancel()
        }
    }

    // MARK: Reading the library

    /// Makes the plan after a scan that found the Add on the chain. Throws `SyncLibraryIncomplete` if it is to be read again
    /// before long.
    func readPlan() async throws { try take(try await sync.withCoordinator { try await $0.planMerge() }) }

    private func take(_ answer: SyncMergeAnswer) throws {
        let shown = reading.library.plan
        defer {
            // Also if there is no other one yet: the next one says that it is another.
            if let shown, shown != reading.library.plan, isWatched, reading.library.reviewed == nil { reading.library.reviewed = shown.digests }
        }
        (reading.library.plan, reading.library.heads, reading.library.needsUpdate) = (nil, [:], false)
        func isMissing(from name: String) { reading.library.missing = (reading.library.missing?.since ?? clock.now(), name) }
        switch answer {
        case .plan(let plan): (reading.library.plan, reading.library.missing) = (plan, nil)
        case .awaitingHead(let heads, let name, let needsUpdate):
            (reading.library.heads, reading.library.needsUpdate) = (heads, needsUpdate)
            isMissing(from: name)
        case .incomplete(let name):
            isMissing(from: name)
            throw SyncLibraryIncomplete(obstacle: nil)
        case .needsUpdate:
            reading.library.missing = nil
            throw SyncLibraryIncomplete(obstacle: .needsUpdate)
        case .forkOpen(let forks):
            reading.library.missing = nil
            throw SyncLibraryIncomplete(obstacle: .forkOpen(forks))
        case .ended: break
        }
    }

    /// Reads and plans the library anew, whatever is known of it, and whatever the last answer met.
    func readAnew() {
        (reading.library, reading.scan, reading.asked, reading.failure, reading.obstacle) = (Library(), nil, nil, nil, nil)
    }

    /// The person opens the window.
    func readOldPlan() {
        guard merging == nil, reading.library.plan != nil, let scan = reading.scan,
              !(0..<Self.planAge ~= clock.now().timeIntervalSince(scan.began)) else { return }
        (reading.scan, reading.asked) = (nil, nil)
    }

    /// What the person sees once the Add was found. `obstacle` is what the last answer met.
    func mergeState(with memberName: String, _ obstacle: SyncJoinObstacle?) -> SyncJoinState {
        let library = reading.library, step: SyncJoinState.Step
        if merging != nil { return SyncJoinState(memberName: memberName, step: .merging, obstacle: nil) }
        if let plan = library.plan {
            step = .plan(plan, isChanged: library.reviewed.map { $0 != plan.digests } ?? false)
        } else if let missing = library.missing, clock.now().timeIntervalSince(missing.since) >= Self.missingWait {
            step = .missingChanges(from: missing.from)
        } else {
            step = .reading
        }
        return SyncJoinState(memberName: memberName, step: step,
                             obstacle: obstacle ?? (library.needsUpdate ? .needsUpdate : library.hasFailed ? .mergeFailed : nil))
    }

    /// The forks come with it, for the person to choose, also when they keep this Mac from leaving.
    func obstacle(_ error: any Error) async -> SyncJoinObstacle {
        guard error as? SyncCoordinatorError == .forkOpen else { return SyncJoinObstacle(error) }
        return .forkOpen((try? await sync.withCoordinator { try await $0.openForks }) ?? [])
    }

    /// The person has chosen this branch of the fork that the obstacle shows. The library is read anew then, or a stored
    /// cancel leaves it. If the chosen side has removed this Mac, the join has ended.
    func choose(_ branch: SyncForkBranch, using authenticator: ManagementAuthenticator) async throws {
        defer { tryAgain() }
        try await sync.withCoordinator { try await $0.choose(branch, using: authenticator) }
        // Not before, because until then the person still has to choose.
        readAnew()
    }

    // MARK: The person's Merge

    /// Merges with the library as the plan on screen says, after one system authentication, and makes this Mac a member.
    /// `allowRemote` is Use Allow from other Macs as the person left it.
    ///
    /// Returns once it has ended, and the state says how: this Mac has joined, or the plan is another one, or there is none
    /// any more, or it is the same one, after `cancel` or the end of the management session. An error, such as a prompt that
    /// was declined or a missing connection, means that nothing was written, and the person can try again.
    package func merge(allowRemote: Bool) async throws {
        guard devices?.managementSessionIsOpen() == true else { throw VaultError.managementAuthenticationRequired }
        guard merging == nil, let shown = state, case .plan(let plan, _) = shown.step else { throw SyncMergeError.changed }
        let merge = Merge(), known = reading
        merging = merge
        state = SyncJoinState(memberName: shown.memberName, step: .merging, obstacle: nil)
        // Until it has ended nothing else is read. A step that runs ends, and what it still learns counts for nothing.
        steps?.cancel()
        goOn()
        let run = Task { try await self.run(merge, plan, after: known, with: shown.memberName, allowRemote: allowRemote) }
        merge.run = run
        try await run.value
    }

    private func run(_ merge: Merge, _ plan: SyncMergePlan, after known: Reading, with memberName: String, allowRemote: Bool) async throws {
        let consent: Result<UInt64, any Error>
        do { consent = .success(try await ask { try await $0.mergeSession() }) } catch { consent = .failure(error) }
        let hold = SessionPolicy.holdIdleExpiry()
        watchSession(of: merge)
        await steps?.value
        reading = known
        (reading.asked, reading.library.reviewed, reading.library.hasFailed) = (nil, plan.digests, false)
        defer {
            hold.release()
            merging = nil
            if state?.step == .merging { state = mergeState(with: memberName, reading.unanswered ?? reading.obstacle) }
            goOn()
        }
        do {
            let session = try consent.get(), began = clock.now()
            let answer = try await sync.withCoordinator { [isOver = merge.isOver] in
                try await $0.merge(plan, allowRemote: allowRemote, in: session) { !isOver.withLock { $0 } }
            }
            guard let answer else {
                reading = Reading()
                state = SyncJoinState(memberName: memberName, step: .joined, obstacle: nil)
                return
            }
            reading.scan?.began = began
            try take(answer)
            (reading.obstacle, reading.failure) = (nil, nil)
        } catch let incomplete as SyncLibraryIncomplete {
            reading.failed(incomplete, tip: known.scan?.tip, at: clock.now())
        } catch SyncMergeError.refused {
            readAnew()
        } catch SyncMergeError.unexpected {
            readAnew()
            reading.library.hasFailed = true
        } catch where merge.isOver.withLock({ $0 }) {
            // The plan is there as before.
        }
    }

    /// Takes back the Merge that runs, and nothing else. If its transaction had begun, this Mac has joined.
    func takeBack(_ merge: Merge) async {
        merge.end()
        cancelPrompt?()
        _ = await merge.run?.result
    }

    /// The scan may take longer than the time that a session may be idle, so it is kept open as during a pairing. It ends
    /// all the same when the person locks it or closes the window, and the Merge ends with it.
    private func watchSession(of merge: Merge) {
        guard let devices, devices.environment.automaticPolling else { return }
        let sleep = devices.environment.sleep
        Task { [weak self] in
            while let self, self.merging === merge {
                self.checkSession()
                try? await sleep(DeviceCoordinator.pairingPollInterval)
            }
        }
    }

    func checkSession() {
        if let merging, devices?.managementSessionIsOpen() != true { merging.end() }
    }

    /// The person has seen that this Mac has joined.
    func dismiss() {
        if state?.step == .joined { state = nil }
    }
}

/// A complete scan that allows no plan, for a reason that neither the tip nor a head by name tells when it is over.
struct SyncLibraryIncomplete: Error {
    let obstacle: SyncJoinObstacle?
}

extension SyncEnrollmentJoin.Reading {
    /// The next scan follows after a while, sooner than after one that failed, or at once after a wake.
    mutating func failed(_ incomplete: SyncLibraryIncomplete, tip: Data?, at date: Date) {
        failed(incomplete.obstacle, tip: tip, at: date, limit: SyncEnrollmentJoin.longestWait)
        (scan, hasWoken) = (nil, false)
    }
}
