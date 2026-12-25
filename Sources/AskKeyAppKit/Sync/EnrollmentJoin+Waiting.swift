import AskKeyDevices
import AskKeyVault
import Foundation

/// The steps that need nobody: sending the confirmation until CloudKit has it, waiting for the Add, and the Leave of a
/// cancelled join (credential-sync spec → State machines → Joining).
///
/// Waiting is cheap. It asks for the tip record alone, and reads the whole zone only when there is a reason to: the tip has
/// changed, the App has started, or, until the Add is found, the Mac has woken, an hour has passed or the deadline has. Then
/// the plan may need a head, which is asked for with the tip, or something else (`EnrollmentJoin+Merging.swift`).
extension SyncEnrollmentJoin {
    static let submissionInterval: TimeInterval = 5
    static let watchedInterval: TimeInterval = 10
    static let interval: TimeInterval = 5 * 60
    nonisolated fileprivate static let scanInterval: TimeInterval = 60 * 60

    /// What this run of the App has seen of the library.
    struct Reading {
        /// A scan, a Leave or an end that did not get through, and is tried again after `delay` or once the tip is another one.
        struct Failure {
            let tip: Data?
            let date: Date
            let count: Int
            let limit: TimeInterval
            var delay: TimeInterval { min(60 * pow(2, Double(count - 1)), limit) }
        }

        var transcript: SyncDigest?
        /// When the tip was asked for last, and why that had no answer.
        var asked: Date?
        var unanswered: SyncJoinObstacle?
        /// When the last complete scan began, and the tip that was there before it.
        var scan: (tip: Data?, began: Date)?
        var hasWoken = false
        var failure: Failure?
        /// What the last scan or Leave met.
        var obstacle: SyncJoinObstacle?
        var library = Library()

        mutating func failed(_ obstacle: SyncJoinObstacle?, tip: Data?, at date: Date, limit: TimeInterval = 60 * 60) {
            let count = failure.map { $0.tip == tip && $0.limit == limit ? $0.count : 0 } ?? 0
            self.obstacle = obstacle
            failure = .init(tip: tip, date: date, count: count + 1, limit: limit)
        }

        /// Whether there is a reason to read the zone, or to try the Leave again.
        func isDue(_ join: SyncUnfinishedJoin, tip: Data?, heads: SyncHeadMarks, at now: Date) -> Bool {
            if let failure { return failure.tip != tip || hasPassed(failure.delay, since: failure.date, at: now) }
            guard !join.isLeaving, let scan, scan.tip == tip, library.heads == heads else { return true }
            if join.isAdded { return false }
            return hasWoken || hasPassed(scanInterval, since: scan.began, at: now)
                || join.enrollment.isPastDeadline(at: now) && !join.enrollment.isPastDeadline(at: scan.began)
        }

        /// Whether to ask for the tip.
        func asks(_ join: SyncUnfinishedJoin, every interval: TimeInterval, at now: Date) -> Bool {
            guard let asked, !hasPassed(interval, since: asked, at: now) else { return true }
            if unanswered != nil { return false }
            if let failure { return hasPassed(failure.delay, since: failure.date, at: now) }
            return join.isLeaving
        }

        func nextRequest(every interval: TimeInterval, at now: Date) -> Date {
            let next = (asked ?? now).addingTimeInterval(interval)
            guard unanswered == nil, let failure else { return next }
            return min(next, failure.date.addingTimeInterval(failure.delay))
        }
    }

    /// The device services have opened or closed, or the gate or the account has changed: what had no answer may have one now.
    func update() {
        if reading.unanswered != nil { reading.asked = nil }
        goOn()
    }

    /// Also when the screen was unlocked, which often follows a wake and then counts as the same one.
    func macWoke() {
        if let scan = reading.scan, hasPassed(60, since: scan.began, at: clock.now()) { reading.hasWoken = true }
        tryAgain()
    }

    /// What has failed waits no longer.
    func tryAgain() {
        (reading.asked, reading.failure) = (nil, nil)
        goOn()
    }

    /// Takes the next step now, if one is due. Without a join it reads that there is none, and does nothing else.
    func goOn() {
        isAsked = true
        timer?.cancel()
        guard steps == nil else { return }
        steps = Task {
            while true {
                isAsked = false
                let next = await step()
                if isAsked { continue }
                guard let next else { break }
                let timer = Task { [clock] in _ = try? await clock.sleep(until: next) }
                self.timer = timer
                await timer.value
                self.timer = nil
            }
            steps = nil
        }
    }

    // MARK: One step

    /// Returns when the next one is due, or nil if there is nothing to wait for.
    private func step() async -> Date? {
        guard merging == nil else { return nil }
        guard let devices, let services = devices.services else {
            if state?.step != .joined { state = nil }
            return nil
        }
        let interval = isWatched ? Self.watchedInterval : Self.interval, join: SyncUnfinishedJoin
        do {
            guard let stored = try await unfinished() else {
                if state?.step != .joined { state = nil }
                return nil
            }
            join = stored
            if join.isAdded, case .awaitingAdd = join.enrollment.state {
                // The App stopped after the chain was stored, and before the state said so.
                try await update(join, to: .pendingMerge)
                return clock.now()
            }
        } catch SyncStorageError.unavailable {
            // Nothing makes it available as long as the App runs.
            state = nil
            return nil
        } catch is SyncEnrollmentChanged {
            return clock.now()
        } catch { return clock.now().addingTimeInterval(interval) }
        // It may have been read before the person cancelled.
        if isAsked { return clock.now() }
        if reading.transcript != join.enrollment.transcript { reading = Reading(transcript: join.enrollment.transcript) }
        show(join)

        if let unsent = join.enrollment.unsentConfirmation(at: clock.now()) {
            var next = clock.now()
            if let reason = submissionWait.reason(at: next) {
                reading.unanswered = .failed(reason)
            } else {
                if await submit(unsent, of: join, to: services.messenger) { return clock.now() }
                next = clock.now().addingTimeInterval(Self.submissionInterval)
            }
            if !isAsked { show(join) }
            // Until CloudKit has the confirmation, no Add can come of it.
            return min(max(next, submissionWait.end ?? next), unsent.expiresAt)
        }
        guard reading.asks(join, every: interval, at: clock.now()) else { return reading.nextRequest(every: interval, at: clock.now()) }
        if session != nil {
            await devices.refresh()
            if await memberHasCancelled() {
                session = nil
                // Unless the Add is on the chain, which a member that cancels does not append.
                try? await end(join)
                return clock.now()
            }
        }
        await look(join)
        // What it has found is stored, and says what comes next.
        return clock.now()
    }

    func show(_ join: SyncUnfinishedJoin) {
        let name = join.enrollment.memberName, obstacle = reading.unanswered ?? reading.obstacle
        let shown = switch join.enrollment.state {
        case .awaitingAdd(let waiting): SyncJoinState(memberName: name, step: .waiting(since: waiting.since), obstacle: obstacle)
        case .cancelled: SyncJoinState(memberName: name, step: join.isAdded ? .leaving : .cancelled, obstacle: obstacle)
        case .pendingMerge, .appending: mergeState(with: name, obstacle)
        }
        if state != shown { state = shown }
    }

    /// Sends the stored confirmation, under a permit of the account that the join began in. True once CloudKit has it, which
    /// it also says of a record that it had already, so an answer that was lost changes nothing.
    private func submit(_ confirmation: DeviceEnvelope, of join: SyncUnfinishedJoin, to messenger: DeviceMessenger) async -> Bool {
        guard !isCancelling, case .awaitingAdd(let waiting) = join.enrollment.state else { return false }
        do {
            let permit = try vault.deviceAccess.permit(boundTo: join.userRecordName)
            submission = permit
            defer { submission = nil }
            try await messenger.submitSyncEnrollmentConfirmation(confirmation, permit: permit)
            try await update(join, to: .awaitingAdd(.init(confirmation: nil, since: waiting.since)))
            return true
        } catch is SyncEnrollmentChanged {
            return true
        } catch {
            if case DeviceTransportError.rateLimited(let wait) = error {
                submissionWait.note(SyncTransportError.rateLimited(retryAfter: wait), at: clock.now())
            }
            reading.unanswered = SyncJoinObstacle(error)
            // Under another account, say, nothing of sync runs, and that is why.
            do { try await sync.withCoordinator { _ in } } catch { reading.unanswered = SyncJoinObstacle(error) }
            return false
        }
    }

    /// What the messenger says of the session, which ends with its time, and when the gate closes.
    private func memberHasCancelled() async -> Bool {
        guard let session else { return false }
        switch await session.messenger.syncEnrollmentPhase(of: session.attempt) {
        case .ended(.cancelledByPeer): return true
        case .confirmed where clock.now() < session.expiry: return false
        default:
            self.session = nil
            return false
        }
    }

    // MARK: Reading the library

    /// Asks for the tip, and for the heads that the plan waits for, and goes on from there if there is a reason to. The tip
    /// that counts is the one from before the scan.
    private func look(_ join: SyncUnfinishedJoin) async {
        let began = clock.now(), endsWithoutAdd = join.enrollment.isPastDeadline(at: began)
        reading.asked = began
        let tip: Data?, heads: SyncHeadMarks
        do {
            // A cancelled join reads nothing for a plan.
            let awaited = join.isLeaving ? [] : Array(reading.library.heads.keys)
            (tip, heads) = try await sync.withCoordinator { try await $0.marks(of: awaited) }
        } catch SyncTransportError.zoneMissing {
            (reading.unanswered, reading.scan) = (nil, nil)
            do {
                try await libraryIsMissing(join, endsWithoutAdd: endsWithoutAdd)
                (reading.obstacle, reading.failure) = (nil, nil)
            } catch SyncTransportError.zoneMissing {
                (reading.obstacle, reading.failure) = (.libraryGone, nil)
            } catch is SyncEnrollmentChanged {
            } catch { reading.failed(SyncJoinObstacle(error), tip: nil, at: clock.now()) }
            return
        } catch {
            reading.unanswered = SyncJoinObstacle(error)
            return
        }
        // The connection is back, so what failed meanwhile need not wait any longer.
        if reading.unanswered != nil { (reading.unanswered, reading.failure) = (nil, nil) }
        guard reading.isDue(join, tip: tip, heads: heads, at: began) else { return }
        do {
            try await advance(join, endsWithoutAdd: endsWithoutAdd)
            (reading.obstacle, reading.failure) = (nil, nil)
            // A Leave reads for itself, and if it was not to be, the next step reads anew.
            reading.scan = join.isLeaving ? nil : (tip, began)
            reading.hasWoken = false
        } catch SyncCoordinatorError.needsNewerVersion where !join.isLeaving {
            // That was a complete answer too.
            (reading.obstacle, reading.failure, reading.scan, reading.hasWoken) = (.needsUpdate, nil, (tip, began), false)
        } catch where error is SyncEnrollmentChanged || error as? SyncMergeError == .refused {
            // The person has cancelled meanwhile, say. What is stored now decides.
        } catch where error is SyncUnavailable || error as? SyncTransportError == .stalePermit {
            reading.unanswered = SyncJoinObstacle(error)
        } catch let incomplete as SyncLibraryIncomplete {
            reading.failed(incomplete, tip: tip, at: clock.now())
        } catch {
            reading.failed(await obstacle(error), tip: tip, at: clock.now())
        }
    }

    /// Reads the zone once and does what follows from it: a cancelled join whose Add is on the chain leaves, and any other
    /// one looks for its Add. `endsWithoutAdd` says that this began late enough for the join to end if there is none. It
    /// throws if there is no answer, or what stands in the way.
    func advance(_ join: SyncUnfinishedJoin, endsWithoutAdd: Bool) async throws {
        do {
            if join.isLeaving { return try await leave(join) }
            let enrollment = join.enrollment
            let answer = try await sync.withCoordinator { try await $0.join(transcript: enrollment.transcript, addedBy: enrollment.memberCard) }
            switch answer {
            case .joined:
                if case .awaitingAdd = enrollment.state { try await update(join, to: .pendingMerge) }
                if join.consentEnds == nil { try await readPlan() }
            case .noAdd: if endsWithoutAdd { try await end(join) }
            case .needsNewerVersion: throw SyncCoordinatorError.needsNewerVersion
            }
        } catch SyncTransportError.zoneMissing {
            try await libraryIsMissing(join, endsWithoutAdd: endsWithoutAdd)
        }
    }

    /// The founder has not created the zone yet, or the library has been deleted since it added this Mac. Then there is
    /// nothing to leave either, and nothing left of a plan.
    private func libraryIsMissing(_ join: SyncUnfinishedJoin, endsWithoutAdd: Bool) async throws {
        if join.isAdded {
            guard join.isLeaving else {
                reading.library = Library()
                throw SyncTransportError.zoneMissing
            }
            try await end(join, libraryIsGone: true)
        } else if endsWithoutAdd {
            try await end(join)
        }
    }

    /// The Leave of a cancelled join, under the consent that its state keeps. Once that is over, a stored Leave is dropped,
    /// unless it got through, and the library waits to be merged again: only a new consent signs or sends another one.
    private func leave(_ join: SyncUnfinishedJoin) async throws {
        if let consentEnds = join.consentEnds, clock.now() < consentEnds {
            let grant = SyncSignatureAuthorization.cancellationGrant(for: join, clock: clock)
            _ = try await sync.withCoordinator {
                try await $0.append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.joinCancelled, finalHead: nil)) }
            }
        } else {
            _ = try await sync.withCoordinator { try await $0.finishAppend() }
            try await update(join, to: .pendingMerge)
            readAnew()
        }
    }
}

/// `date` lies ahead once the clock was set back, and then says nothing.
private func hasPassed(_ interval: TimeInterval, since date: Date, at now: Date) -> Bool {
    now < date || now >= date.addingTimeInterval(interval)
}

extension SyncUnfinishedJoin {
    /// The person has cancelled, but this Mac is on the list.
    var isLeaving: Bool { isAdded && consentEnds != nil }
}

private extension SyncEnrollment {
    /// The confirmation, while it is not over and CloudKit may not have it.
    func unsentConfirmation(at date: Date) -> DeviceEnvelope? {
        guard case .awaitingAdd(let waiting) = state, let confirmation = waiting.confirmation, date < confirmation.expiresAt else { return nil }
        return confirmation
    }
}
