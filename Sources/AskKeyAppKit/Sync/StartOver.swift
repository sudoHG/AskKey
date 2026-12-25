import AskKeyDevices
import AskKeyVault
import Foundation

enum SyncStartOverState: Equatable, Sendable {
    case idle
    case founding
    /// This Mac is in no library, and the founding waits for `proceed`. Nil: the person has ended the prompt, or the consent
    /// has ended.
    case stopped(SyncLibraryObstacle?)
    /// This Mac is the only member of the new library. The others join it.
    case founded
}

extension SyncServices {
    /// This Mac's binding while its library is gone from iCloud (credential-sync spec → Sending → Account, quota and zone loss).
    /// Another one may take its place.
    var goneBinding: Data? {
        guard case .running(let status?) = state, status.fetchFailure == .zoneMissing else { return nil }
        return running?.binding
    }
}

/// *Start Over* on a Mac whose library is gone (credential-sync spec → Removal, leaving, erase and reset): it founds a new one
/// from this Mac's credentials, without an Add (`Founding.swift`). The transaction that begins the founding ends the old
/// binding, so until then nothing has changed, and from then on this Mac is in no library until the founding has ended. After
/// a relaunch `SyncServices.state` says that it is `unfinished`, and `proceed` or `giveUp` ends that.
@Observable
@MainActor
final class SyncStartOver {
    private(set) var state = SyncStartOverState.idle

    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var isGivingUp = false
    /// The consent to the Found, until the library is founded or the person closes this.
    @ObservationIgnored private var grant: SyncSignatureGrant?
    /// The system's prompt, while it is open.
    @ObservationIgnored private var prompt: Task<SyncSignatureGrant, any Error>?
    /// The page may close while CloudKit still decides whether a prompt is needed.
    @ObservationIgnored private var promptCancellations = 0
    /// Counts the runs, because one that the person gave up says nothing any more.
    @ObservationIgnored private var runs = 0

    private var vault: Vault { sync.vault }

    init(_ sync: SyncServices, _ environment: DeviceCoordinatorEnvironment) { (self.sync, self.environment) = (sync, environment) }

    /// How many undecided conflicts, holds and collisions it ends, for the person to know beforehand.
    func decisionsEnding() async throws -> Int { try await Self.decisionsEnding(in: vault) }

    /// The person has confirmed. Returns once the new library is founded or that has stopped, which `state` says. Throws a
    /// `SyncLibraryObstacle`, or why they are not authenticated, while nothing has changed.
    func begin() async throws {
        guard state != .founding, !isAsking else { return }
        _ = try goneBinding
        isAsking = true
        defer { isAsking = false }
        let founding: SyncFounding
        do { founding = try sync.newFounding(named: environment.displayName()) } catch { throw SyncLibraryObstacle(error) }
        try await authorize(founding)
        do {
            // The prompt may have been open for long.
            try sync.begin(founding, allowRemote: allowsRemote, replacing: goneBinding)
        } catch {
            endConsent()
            throw SyncLibraryObstacle(error)
        }
        await found(since: promptCancellations)
    }

    /// Goes on with a founding that has stopped, also one of an earlier run of the App. The system asks again only if the Found
    /// is still to be sent and the consent has ended.
    func proceed(givingUpIfPossible: Bool = false) async {
        let cancellations = promptCancellations
        // Without an answer it stays, and the row says why.
        if givingUpIfPossible, (try? await giveUp()) != false { return }
        // One for the first Add goes on with that.
        guard state != .founding, !isGivingUp, (try? vault.unfinishedSyncFounding() != nil && vault.syncEnrollment() == nil) == true else {
            return
        }
        await found(since: cancellations)
    }

    /// The person gives it up, and this Mac is in no library. False if the new one stays, because it is in iCloud already: then
    /// only `proceed` ends this. Throws if CloudKit has to say which, and does not.
    func giveUp() async throws -> Bool {
        runs += 1
        (state, isGivingUp) = (.stopped(nil), true)
        defer { isGivingUp = false }
        endConsent()
        do {
            let isGone = try await sync.endFounding()
            if isGone { state = .idle }
            return isGone
        } catch {
            let obstacle = SyncLibraryObstacle(error)
            state = .stopped(obstacle)
            throw obstacle
        }
    }

    /// Calls off the prompt. Whatever needs no new consent goes on.
    func cancelPrompt() {
        promptCancellations += 1
        prompt?.cancel()
    }

    /// The person has read how it ended, or closes this while it waits.
    func dismiss() {
        guard state != .founding else { return }
        endConsent()
        if state == .founded { state = .idle }
    }

    private func found(since cancellations: Int) async {
        runs += 1
        let run = runs, hold = SessionPolicy.holdIdleExpiry()
        defer { hold.release() }
        state = .founding
        let next: SyncStartOverState
        do {
            try await sync.resumeFounding { founding in
                if let grant = self.grant, grant.isLive { return grant }
                guard self.promptCancellations == cancellations else { throw DeviceIdentityError.authenticationCancelled }
                return try await self.authorize(founding)
            }
            next = try vault.syncBinding()?.isMember == true ? .founded : .idle
        } catch DeviceIdentityError.authenticationCancelled, DeviceIdentityError.authenticationFailed,
                VaultError.managementAuthenticationRequired {
            // What the consent covers was signed, or it covers nothing any more, so the next try asks anew.
            next = .stopped(nil)
        } catch { next = .stopped(SyncLibraryObstacle(error)) }
        guard run == runs else { return }
        state = next
        if next == .founded || next == .stopped(nil) { endConsent() }
    }

    @discardableResult
    private func authorize(_ founding: SyncFounding) async throws -> SyncSignatureGrant {
        endConsent()
        let authorization = SyncSignatureAuthorization(vault: vault, authenticate: environment.authenticate)
        // A task of its own, because the one that waits for it goes on to CloudKit.
        let prompt = Task {
            try await authorization.grant([founding.operation], in: founding.libraryID,
                                          reason: ManagementAuthenticationAction.startSyncedLibrary.reasonKey)
        }
        self.prompt = prompt
        defer { self.prompt = nil }
        let result = await prompt.result
        guard !prompt.isCancelled else {
            (try? result.get())?.end()
            throw DeviceIdentityError.authenticationCancelled
        }
        let grant = try result.get()
        self.grant = grant
        return grant
    }

    private func endConsent() {
        grant?.end()
        grant = nil
    }

    private var goneBinding: Data {
        get throws {
            if let gone = sync.goneBinding { return gone }
            if case .running = sync.state { throw SyncLibraryObstacle.notGone }
            throw SyncLibraryObstacle.unavailable(sync.state)
        }
    }

    /// Use Allow from other Macs as the old library has it. Whatever does not read as on is off.
    private var allowsRemote: Bool {
        guard let library = (try? vault.syncBinding()).flatMap({ SyncID(rawValue: $0.libraryID) }) else { return false }
        return (try? vault.syncAllowRemote(libraryID: library))?.isOn == true
    }

    /// Off the main actor, because it opens every stored row.
    private nonisolated static func decisionsEnding(in vault: Vault) async throws -> Int { try vault.syncDecisionsEnding() }
}
