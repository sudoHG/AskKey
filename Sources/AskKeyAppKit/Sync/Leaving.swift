import AskKeyDevices
import AskKeyVault
import Foundation

/// Why sync cannot go on here, so that no Leave would get through. Each of these can last.
enum SyncLeaveCause: Equatable, Sendable {
    /// Another Apple Account than the library's is signed in, or none is.
    case otherAccount, noAccount
    case storageFull, needsNewerVersion
    /// The writer counter's Keychain mark does not open.
    case counterMarkRefused
    /// Any freeze but a fork, which the person can end.
    case frozen
    case libraryGone
    /// What is stored about the library does not open.
    case unreadable
}

/// How this Mac leaves now.
enum SyncLeaveWay: Equatable, Sendable {
    /// With a Leave, which every other Mac sees.
    case leave
    /// Sync ends on this Mac, and nothing says so to the others.
    case onThisMacOnly(SyncLeaveCause)
    case refused(SyncLeaveObstacle)
}

/// Why this Mac does not leave now, or what stopped it.
enum SyncLeaveObstacle: Error, Equatable, Sendable {
    /// The person has to choose a branch first.
    case forkOpen
    /// Nothing was read to its end since the App started, or since the account was checked anew.
    case notFetched
    /// Sync does not run here now (`SyncServices.state`).
    case unavailable(SyncServicesState)
    /// It cannot go on, which it still could when the person began.
    case cannotGoOn(SyncLeaveCause)
    /// CloudKit does not have the head that the Leave would name, and nothing else says why.
    case headNotSaved
    /// What CloudKit or the network last answered, or `other`.
    case failed(SyncTransportError)

    init(_ error: any Error) {
        self = switch error {
        case let obstacle as Self: obstacle
        case let unavailable as SyncUnavailable: .unavailable(unavailable.state)
        case SyncCoordinatorError.forkOpen: .forkOpen
        case SyncCoordinatorError.needsNewerVersion: .cannotGoOn(.needsNewerVersion)
        case SyncCoordinatorError.headNotSaved: .headNotSaved
        case SyncStorageError.keychainValueRefused: .cannotGoOn(.counterMarkRefused)
        case SyncTransportError.quotaExceeded: .cannotGoOn(.storageFull)
        case SyncTransportError.zoneMissing: .cannotGoOn(.libraryGone)
        case let error as SyncTransportError: .failed(error)
        default: .failed(.other)
        }
    }
}

/// What of this Mac's CloudKit has not confirmed.
struct SyncUnconfirmed: Equatable, Sendable {
    /// Whose newest change it is, by credential ID.
    var credentials: [String] = []
    /// Every credential, group and branch with one.
    var count = 0
    /// The changes that do not open. Nobody can say what they are about.
    var unreadableCount = 0

    var isEmpty: Bool { count == 0 && unreadableCount == 0 }
}

/// What the person is told before a Leave is confirmed.
struct SyncLeaveReview: Equatable, Sendable {
    let way: SyncLeaveWay
    /// After an end on this Mac only, this Mac's entry has to be removed on another one, and until then it cannot join the
    /// same library again.
    let leavesEntry: Bool
    /// What the only member that stays is left with, if one alone does.
    let lastMember: SyncLastMember?
}

enum SyncLeavingState: Equatable, Sendable {
    case idle
    /// This Mac sends what it still has. It leaves once CloudKit has everything, or without it (`leaveWithoutUnsent`).
    case sending(SyncUnconfirmed)
    /// The head and the Leave are on their way.
    case leaving
    /// The person can try again, or end sync on this Mac only.
    case stopped(SyncLeaveObstacle)
    case left
    case endedOnThisMac(leavesEntry: Bool)
}

/// Taking this Mac out of its library (credential-sync spec → Removal, leaving, erase and reset). The person confirms with one
/// system authentication, which covers one Leave. The flow keeps the management session open while it gets on. Once it has
/// stopped, or nothing has changed for `patience`, the session ends as ever when nobody uses the window; the flow ends with
/// it, and nothing of it is sent any more. Whether this Mac has left, the binding says.
///
/// For the screens: from `begin` until `state` is `idle`, `left` or `endedOnThisMac`, they offer nothing else that appends a
/// statement, because any other append sends a stored Leave first, also while this one is `stopped`. If another Mac removes
/// this one meanwhile, `state` may be `stopped(.failed(.other))` for a moment, and then is `idle`; `SyncServices.state` is
/// `ended(.removed)`, which counts.
@Observable
@MainActor
final class SyncLeaving {
    /// How often the flow renews the Vault's own management session, which ends after five minutes.
    static let renewalInterval: TimeInterval = 60
    /// How long the flow keeps the session open while the count of what CloudKit has not confirmed stays the same.
    static let patience: TimeInterval = 10 * 60

    /// One Leave, from the authentication on.
    @MainActor
    private final class Attempt {
        let session: UInt64
        /// The person has confirmed an end on this Mac only, so nothing is ever sent for them.
        let isForThisMacOnly: Bool
        /// Nil where no library can be named, so nothing can be signed.
        var grant: SyncSignatureGrant?
        var leavesUnsent = false
        /// While both are set, the management session stays open.
        private var hold: SessionExpiryHold?
        private var renewal: Task<Void, Never>?

        init(session: UInt64, isForThisMacOnly: Bool, grant: SyncSignatureGrant?) {
            (self.session, self.isForThisMacOnly, self.grant) = (session, isForThisMacOnly, grant)
        }

        /// `renewing` runs until the session is let go. Nothing changes while it is held.
        func holdSession(renewing: @escaping @MainActor () async -> Void) {
            guard hold == nil else { return }
            hold = SessionPolicy.holdIdleExpiry()
            renewal = Task { await renewing() }
        }

        func letSessionGo() {
            renewal?.cancel()
            hold?.release()
            (renewal, hold) = (nil, nil)
        }

        func end() {
            grant?.end()
            letSessionGo()
        }
    }

    private(set) var state = SyncLeavingState.idle

    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    @ObservationIgnored private var attempt: Attempt?
    /// Counts what the person ends, also while the system still asks.
    @ObservationIgnored private var ends = 0
    @ObservationIgnored private var isAsking = false
    /// The system asks for another consent (`consentAgain`).
    @ObservationIgnored private var prompt: Task<SyncSignatureGrant?, any Error>?
    var isAskingAgain: Bool { prompt != nil }
    @ObservationIgnored private var isEndingHere = false
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var runsAgain = false

    private var vault: Vault { sync.vault }

    init(_ sync: SyncServices, _ environment: DeviceCoordinatorEnvironment) {
        (self.sync, self.environment) = (sync, environment)
        sync.onNews.append { [weak self] in
            guard let self, attempt != nil, !isEndingHere, !endedWithBinding() else { return }
            if case .sending = state { go() }
        }
    }

    // MARK: Before it is confirmed

    /// Judged from what this Mac knows, without asking anybody.
    var way: SyncLeaveWay {
        switch sync.state {
        case .unreadable: .onThisMacOnly(.unreadable)
        case .waiting(.accountChanged): .onThisMacOnly(.otherAccount)
        case .waiting(.noAccount), .waiting(.restricted): .onThisMacOnly(.noAccount)
        case .running(let status?):
            if let cause = Self.cause(status) { .onThisMacOnly(cause) }
            else if status.freeze == .fork { .refused(.forkOpen) }
            else { status.hasFetched ? .leave : .refused(.notFetched) }
        default: .refused(.unavailable(sync.state))
        }
    }

    private static func cause(_ status: SyncStatus) -> SyncLeaveCause? {
        if status.fetchFailure == .zoneMissing { return .libraryGone }
        if status.needsNewerVersion { return .needsNewerVersion }
        if status.freeze != nil, status.freeze != .fork { return .frozen }
        if status.isCounterMarkRefused { return .counterMarkRefused }
        return status.isOverQuota ? .storageFull : nil
    }

    func review() async -> SyncLeaveReview {
        let way = way, leavesEntry = await leavesEntry
        guard way == .leave, let pass = await sync.running?.coordinator.pass else {
            return SyncLeaveReview(way: way, leavesEntry: leavesEntry, lastMember: nil)
        }
        return SyncLeaveReview(way: way, leavesEntry: leavesEntry, lastMember: pass.lastMember(after: pass.update.admission))
    }

    /// Unless this Mac is the only member, as far as anything here says.
    private var leavesEntry: Bool {
        get async {
            if way == .onThisMacOnly(.libraryGone) { return false }
            if let pass = await sync.running?.coordinator.pass { return pass.chain.state.members.count != 1 }
            return await Self.memberCount(in: vault) != 1
        }
    }

    // MARK: The person's steps

    /// The person has confirmed what `review` said. Returns once the system has authenticated them, and `state` says the rest.
    /// Throws a `SyncLeaveObstacle` before it asks, and otherwise why they are not authenticated.
    func begin() async throws {
        guard attempt == nil, !isAsking else { return }
        let confirmed = way, began = ends
        if case .refused(let obstacle) = confirmed { throw obstacle }
        isAsking = true
        defer { isAsking = false }
        var isForThisMacOnly = false
        if case .onThisMacOnly = confirmed { isForThisMacOnly = true }
        let attempt = try await authorize(forThisMacOnly: isForThisMacOnly)
        guard ends == began else {
            attempt.end()
            throw DeviceIdentityError.authenticationCancelled
        }
        self.attempt = attempt
        holdSession(for: attempt)
        if endedWithBinding() { return }
        // Also if sync could go on here by now: a Leave is not what the person has confirmed.
        if isForThisMacOnly { return await endOnThisMac() }
        switch way {
        case .leave:
            state = .sending(SyncUnconfirmed())
            // What failed before goes again after a fetch.
            sync.managementWindowOpened()
            go()
        case .onThisMacOnly(let cause): stop(.cannotGoOn(cause))
        case .refused(let obstacle): stop(obstacle)
        }
    }

    private func authorize(forThisMacOnly: Bool) async throws -> Attempt {
        let grant = try await consent()
        guard let session = vault.managementSessionID else {
            grant?.end()
            throw VaultError.managementAuthenticationRequired
        }
        return Attempt(session: session, isForThisMacOnly: forThisMacOnly, grant: grant)
    }

    private func consent() async throws -> SyncSignatureGrant? {
        let authorization = SyncSignatureAuthorization(vault: vault, authenticate: environment.authenticate)
        let reason = ManagementAuthenticationAction.leaveSync.reasonKey
        if let library = (try? vault.syncBinding()).flatMap({ SyncID(rawValue: $0.libraryID) }) {
            return try await authorization.grant([.leave(.leaveSync)], in: library, reason: reason)
        }
        try await authorization.consent(reason: reason)
        return nil
    }

    /// The person leaves without what CloudKit has not confirmed. It stays on this Mac only.
    func leaveWithoutUnsent() {
        guard let attempt, case .sending = state else { return }
        attempt.leavesUnsent = true
        holdSession(for: attempt)
        go()
    }

    /// Under the same authentication, and in the way that the person confirmed. A Leave that is stored goes first, with the head
    /// that it names.
    func tryAgain() {
        guard let attempt, !isEndingHere, case .stopped = state else { return }
        if attempt.isForThisMacOnly {
            Task { await endOnThisMac() }
            return
        }
        // Nothing has kept it open since.
        guard vault.renewManagementSession(attempt.session) else { return cancel() }
        // What was changed since is not what the person has left behind.
        attempt.leavesUnsent = false
        state = .sending(SyncUnconfirmed())
        holdSession(for: attempt)
        go()
    }

    /// Ends sync here without a Leave, where it cannot go on or a Leave was stopped. Nothing is asked again, sent or fetched.
    func endOnThisMac() async {
        guard let attempt, run == nil, !isEndingHere else { return }
        switch (state, way) {
        case (.stopped, _), (_, .onThisMacOnly): break
        default: guard attempt.isForThisMacOnly else { return }
        }
        guard vault.renewManagementSession(attempt.session) else { return cancel() }
        isEndingHere = true
        defer { isEndingHere = false }
        let leavesEntry = await leavesEntry
        guard self.attempt === attempt else { return }
        do {
            try await Self.endSync(in: vault)
            end(as: .endedOnThisMac(leavesEntry: leavesEntry))
        } catch where self.attempt === attempt { stop(SyncLeaveObstacle(error)) } catch {}
        sync.compare()
    }

    /// The person closes the flow, or the management session has ended. A Leave that CloudKit has by then counts all the same.
    func cancel() {
        ends += 1
        guard attempt != nil else { return }
        end(as: .idle)
        // What the Leave held back goes on.
        sendWhatWaits()
    }

    /// The person has read how it ended.
    func dismiss() {
        if attempt == nil { state = .idle }
    }

    // MARK: The Leave

    private func end(as state: SyncLeavingState) {
        prompt?.cancel()
        attempt?.end()
        (attempt, self.state) = (nil, state)
    }

    /// It waits for the person, who may be gone.
    private func stop(_ obstacle: SyncLeaveObstacle) {
        state = .stopped(obstacle)
        attempt?.letSessionGo()
    }

    /// The binding has ended, by this Leave, whatever became of its answer, or by another Mac's Remove, and the flow does too.
    private func endedWithBinding() -> Bool {
        switch sync.state {
        case .ended, .noLibrary, .unfinished: end(as: hasLeft ? .left : .idle)
        default: return false
        }
        return true
    }

    private func holdSession(for attempt: Attempt) {
        attempt.holdSession { [weak self] in await self?.keepSessionOpen(attempt) }
    }

    private func keepSessionOpen(_ attempt: Attempt) async {
        guard let clock = environment.backend?.clock else { return }
        var count: Int?, since = clock.now()
        while self.attempt === attempt {
            guard environment.isManagementSessionActive(), vault.renewManagementSession(attempt.session) else { return cancel() }
            if case .sending(let unconfirmed) = state {
                if unconfirmed.count != count {
                    (count, since) = (unconfirmed.count, clock.now())
                } else if clock.now().timeIntervalSince(since) >= Self.patience { return attempt.letSessionGo() }
            } else { count = nil }
            do { try await clock.sleep(until: clock.now().addingTimeInterval(Self.renewalInterval)) } catch { return }
        }
    }

    private func go() {
        runsAgain = true
        guard run == nil else { return }
        run = Task {
            while runsAgain, let attempt {
                runsAgain = false
                await advance(attempt)
            }
            run = nil
        }
    }

    private func advance(_ attempt: Attempt) async {
        guard case .sending = state, !endedWithBinding() else { return }
        // The binding did not open when the person confirmed, and now it does.
        guard let grant = attempt.grant else { return stop(.failed(.other)) }
        switch way {
        case .leave: break
        case .onThisMacOnly(let cause): return stop(.cannotGoOn(cause))
        // It may be over in a moment, and then comes here again.
        case .refused(.unavailable), .refused(.notFetched): return
        case .refused(let obstacle): return stop(obstacle)
        }
        // A Leave that is stored goes first, with the head that it names. What was changed since is asked about only if that one
        // can never be on the chain.
        let isStored = (try? await sync.running?.coordinator.awaitsLeave) == true
        guard self.attempt === attempt, case .sending(let last) = state else { return }
        if !attempt.leavesUnsent, !isStored {
            let unconfirmed = await Self.unconfirmed(in: vault, for: sync.card)
            guard self.attempt === attempt, case .sending = state else { return }
            guard let unconfirmed else { return stop(.failed(.other)) }
            // The person may have said so meanwhile.
            guard unconfirmed.isEmpty || attempt.leavesUnsent else {
                // It moves again, or for the first time.
                if unconfirmed.count != last.count { holdSession(for: attempt) }
                return state = .sending(unconfirmed)
            }
        }
        state = .leaving
        holdSession(for: attempt)
        var obstacle: SyncLeaveObstacle?, isUnsent = false, isSpent = false
        do {
            let leavesUnsent = attempt.leavesUnsent
            try await sync.withCoordinator { try await $0.leaveSync(approvedBy: grant, withoutUnsent: leavesUnsent) }
        } catch is SyncUnsentChanges { isUnsent = true } catch DeviceIdentityError.authenticationCancelled { isSpent = true } catch {
            obstacle = SyncLeaveObstacle(error)
        }
        guard self.attempt === attempt else { return }
        if hasLeft { return end(as: .left) }
        guard vault.managementSessionID == attempt.session else { return cancel() }
        // Something was changed since, so it is sent first, also if a stored Leave has held it back until now.
        if isUnsent {
            state = .sending(SyncUnconfirmed())
            sendWhatWaits()
            return go()
        }
        if isSpent { return await consentAgain(attempt) }
        stop(obstacle ?? .failed(.other))
    }

    /// The consent signs one Leave after each statement. The one that it has signed cannot go any more, because this Mac has
    /// sent something since that its head does not name, and the chain is where it was. So the person is asked anew.
    private func consentAgain(_ attempt: Attempt) async {
        attempt.grant?.end()
        // In a task of its own, because nothing cancels the run.
        let prompt = Task { try await consent() }
        self.prompt = prompt
        defer { self.prompt = nil }
        do {
            let grant = try await prompt.value
            guard self.attempt === attempt else {
                grant?.end()
                return
            }
            attempt.grant = grant
            state = .sending(SyncUnconfirmed())
            go()
        } catch { if self.attempt === attempt { cancel() } }
    }

    private func sendWhatWaits() {
        if let schedule = sync.running?.schedule { Task { await schedule.localChange() } }
    }

    private var hasLeft: Bool { (try? vault.syncBinding())?.state == .left }

    // Off the main actor, because a pass of the coordinator that runs may hold the database.

    private nonisolated static func unconfirmed(in vault: Vault, for card: DeviceCard?) async -> SyncUnconfirmed? {
        guard let card, let sends = try? vault.syncOutboundStatus(writer: card.deviceID),
              let credentials = try? vault.syncCredentialIDs(of: Array(sends.waiting)) else { return nil }
        return SyncUnconfirmed(credentials: Set(credentials).sorted(), count: sends.waiting.count, unreadableCount: sends.unreadableCount)
    }

    /// The members of the library by the stored list; 0 where nothing says so.
    private nonisolated static func memberCount(in vault: Vault) async -> Int {
        guard let library = (try? vault.syncBinding()).flatMap({ SyncID(rawValue: $0.libraryID) }), let list = try? vault.syncMemberList() else {
            return 0
        }
        return list.entries.count { $0.library == library && $0.isOnPath && $0.departure == nil }
    }

    private nonisolated static func endSync(in vault: Vault) async throws { try vault.endSyncOnThisMac() }
}
