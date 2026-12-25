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
    /// The person did not authenticate, or the management session has ended.
    case notAuthenticated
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
        case is DeviceIdentityError, VaultError.managementAuthenticationRequired: .notAuthenticated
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
/// system authentication, which covers one Leave. Up to its end the flow keeps the management session open; when that is
/// closed, the flow ends, and nothing of it is sent any more. Whether this Mac has left, the binding says.
///
/// For the screens: from `begin` until `state` is `idle`, `left` or `endedOnThisMac`, they offer nothing else that appends a
/// statement, because any other append sends a stored Leave first, also while this one is `stopped`. If another Mac removes
/// this one meanwhile, `state` may be `stopped(.failed(.other))`, and `SyncServices.state` is `ended(.removed)`, which counts.
@Observable
@MainActor
final class SyncLeaving {
    /// How often the flow renews the Vault's own management session, which ends after five minutes.
    static let renewalInterval: TimeInterval = 60

    /// One Leave, from the authentication on.
    @MainActor
    private final class Attempt {
        let session: UInt64
        /// Nil where no library can be named, so nothing can be signed.
        let grant: SyncSignatureGrant?
        var leavesUnsent = false
        private let hold = SessionPolicy.holdIdleExpiry()
        private var renewal: Task<Void, Never>?

        init(session: UInt64, grant: SyncSignatureGrant?) { (self.session, self.grant) = (session, grant) }

        func renew(_ body: @escaping @MainActor () async -> Void) { renewal = Task { await body() } }

        func end() {
            grant?.end()
            renewal?.cancel()
            hold.release()
        }
    }

    private(set) var state = SyncLeavingState.idle

    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    @ObservationIgnored private var attempt: Attempt?
    /// Counts what the person ends, also while the system still asks.
    @ObservationIgnored private var ends = 0
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var runsAgain = false

    private var vault: Vault { sync.vault }

    init(_ sync: SyncServices, _ environment: DeviceCoordinatorEnvironment) {
        (self.sync, self.environment) = (sync, environment)
        sync.onNews.append { [weak self] in
            if let self, case .sending = state { go() }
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

    /// Without an answer it does.
    private var leavesEntry: Bool {
        get async {
            if way == .onThisMacOnly(.libraryGone) { return false }
            return await sync.running?.coordinator.pass?.chain.state.members.count != 1
        }
    }

    // MARK: The person's steps

    /// The person has confirmed what `review` said. Returns once the system has authenticated them, and `state` says the rest.
    func begin() async throws {
        guard attempt == nil, !isAsking else { return }
        let confirmed = way, began = ends
        if case .refused(let obstacle) = confirmed { throw obstacle }
        isAsking = true
        defer { isAsking = false }
        let attempt: Attempt
        do { attempt = try await authorize() } catch { throw SyncLeaveObstacle(error) }
        guard ends == began else {
            attempt.end()
            throw SyncLeaveObstacle.notAuthenticated
        }
        self.attempt = attempt
        attempt.renew { [weak self] in await self?.keepSessionOpen(attempt) }
        switch (confirmed, way) {
        case (_, .leave):
            state = .sending(SyncUnconfirmed())
            // What failed before goes again after a fetch.
            sync.managementWindowOpened()
            go()
        case (.onThisMacOnly, .onThisMacOnly): await endOnThisMac()
        case (_, .onThisMacOnly(let cause)): state = .stopped(.cannotGoOn(cause))
        case (_, .refused(let obstacle)): state = .stopped(obstacle)
        }
    }

    private func authorize() async throws -> Attempt {
        let authorization = SyncSignatureAuthorization(vault: vault, authenticate: environment.authenticate)
        let reason = ManagementAuthenticationAction.leaveSync.reasonKey
        var grant: SyncSignatureGrant?
        if let library = (try? vault.syncBinding()).flatMap({ SyncID(rawValue: $0.libraryID) }) {
            grant = try await authorization.grant([.leave(.leaveSync)], in: library, reason: reason)
        } else {
            try await authorization.consent(reason: reason)
        }
        guard let session = vault.managementSessionID else {
            grant?.end()
            throw VaultError.managementAuthenticationRequired
        }
        return Attempt(session: session, grant: grant)
    }

    /// The person leaves without what CloudKit has not confirmed. It stays on this Mac only.
    func leaveWithoutUnsent() {
        guard let attempt, case .sending = state else { return }
        attempt.leavesUnsent = true
        go()
    }

    /// Under the same authentication. A Leave that is stored goes first, with the head that it names.
    func tryAgain() {
        guard attempt != nil, case .stopped = state else { return }
        state = .sending(SyncUnconfirmed())
        go()
    }

    /// Ends sync here without a Leave, where it cannot go on or a Leave was stopped. Nothing is asked again, sent or fetched.
    func endOnThisMac() async {
        guard let attempt, run == nil else { return }
        guard vault.managementSessionID == attempt.session else { return end(as: .stopped(.notAuthenticated)) }
        let leavesEntry = await leavesEntry
        guard self.attempt === attempt else { return }
        attempt.grant?.end()
        do {
            try await Self.endSync(in: vault)
            end(as: .endedOnThisMac(leavesEntry: leavesEntry))
        } catch { state = .stopped(SyncLeaveObstacle(error)) }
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
        attempt?.end()
        (attempt, self.state) = (nil, state)
    }

    private func keepSessionOpen(_ attempt: Attempt) async {
        guard let clock = environment.backend?.clock else { return }
        while self.attempt === attempt {
            guard environment.isManagementSessionActive(), vault.renewManagementSession(attempt.session) else { return cancel() }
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
        guard case .sending = state else { return }
        // The binding did not open when the person confirmed, and now it does.
        guard let grant = attempt.grant else { return state = .stopped(.failed(.other)) }
        switch way {
        case .leave: break
        case .onThisMacOnly(let cause): return state = .stopped(.cannotGoOn(cause))
        case .refused(.unavailable(.ended)), .refused(.unavailable(.noLibrary)), .refused(.unavailable(.unfinished)):
            return end(as: hasLeft ? .left : .idle)
        // It may be over in a moment, and then comes here again.
        case .refused(.unavailable), .refused(.notFetched): return
        case .refused(let obstacle): return state = .stopped(obstacle)
        }
        // A Leave that is stored goes first, with the head that it names. What was changed since is asked about only if that one
        // can never be on the chain.
        let isStored = (try? await sync.running?.coordinator.awaitsLeave) == true
        guard self.attempt === attempt, case .sending = state else { return }
        if !attempt.leavesUnsent, !isStored {
            let unconfirmed = await Self.unconfirmed(in: vault, for: sync.card)
            guard self.attempt === attempt, case .sending = state else { return }
            guard let unconfirmed else { return state = .stopped(.failed(.other)) }
            // The person may have said so meanwhile.
            guard unconfirmed.isEmpty || attempt.leavesUnsent else { return state = .sending(unconfirmed) }
        }
        state = .leaving
        var obstacle: SyncLeaveObstacle?, isUnsent = false
        do {
            let leavesUnsent = attempt.leavesUnsent
            try await sync.withCoordinator { try await $0.leaveSync(approvedBy: grant, withoutUnsent: leavesUnsent) }
        } catch is SyncUnsentChanges { isUnsent = true } catch { obstacle = SyncLeaveObstacle(error) }
        guard self.attempt === attempt else { return }
        if hasLeft { return end(as: .left) }
        // Something was changed since, so it is sent first, also if a stored Leave has held it back until now.
        if isUnsent {
            state = .sending(SyncUnconfirmed())
            sendWhatWaits()
            return go()
        }
        state = .stopped(obstacle ?? .failed(.other))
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

    private nonisolated static func endSync(in vault: Vault) async throws { try vault.endSyncOnThisMac() }
}
