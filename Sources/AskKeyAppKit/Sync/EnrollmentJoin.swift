import AskKeyDevices
import AskKeyVault
import Foundation

/// What this Mac's join is at once it has signed its confirmation (credential-sync spec → State machines → Joining). Before
/// that, `SyncEnrollmentPairing.phase` says it, which is nil while this Mac looks for the other one. After it, the binding
/// says how the join ended (`SyncServicesState.ended`).
package struct SyncJoinState: Equatable, Sendable {
    package enum Step: Equatable, Sendable {
        /// For the other Mac to add this one.
        case waiting(since: Date)
        /// The Add was found. The library is read, or is not all here yet.
        case reading
        /// The same for more than ten minutes: this Mac's changes have not arrived, or its head speaks against the chain.
        case missingChanges(from: String)
        /// What a merge would do, for the person to confirm. `isChanged`: the plan that they saw last was another one.
        case plan(SyncMergePlan, isChanged: Bool)
        /// The person has confirmed, and the commit has not ended.
        case merging
        /// This Mac is a member, until the person has seen that (`dismiss`).
        case joined
        /// The person has cancelled, and no Add has been found: for them this Mac is in no library.
        case cancelled
        /// The person has cancelled, but this Mac is on the list until its Leave gets through.
        case leaving
    }

    let memberName: String
    package let step: Step
    package let obstacle: SyncJoinObstacle?
}

/// Why a join does not go on now.
package enum SyncJoinObstacle: Equatable, Sendable {
    /// Sync does not run on this Mac, for example because another iCloud account is signed in.
    case unavailable(SyncServicesState)
    /// What CloudKit or the network last answered.
    case failed(SyncTransportError)
    /// The library, or this Mac's Add, is in a format that only a newer version reads.
    case needsUpdate
    /// The library that had added this Mac is no longer in iCloud. Only a cancel is left.
    case libraryGone
    /// Two Macs have changed the list at once. Until the person has chosen (`choose`), this Mac does not merge, and does not
    /// leave either as long as it follows neither side.
    case forkOpen([SyncOpenFork])
    /// A Merge has failed although nothing had changed. Nothing was written, and the person can try the plan again.
    case mergeFailed

    init(_ error: any Error) {
        self = switch error {
        case let error as SyncUnavailable: .unavailable(error.state)
        case SyncTransportError.zoneMissing: .libraryGone
        case DeviceTransportError.networkUnavailable, DeviceTransportError.connectionLost: .failed(.networkUnavailable)
        case DeviceTransportError.rateLimited(let wait): .failed(.rateLimited(retryAfter: wait))
        case let error as SyncTransportError: .failed(error)
        case SyncCoordinatorError.needsNewerVersion: .needsUpdate
        case SyncCoordinatorError.forkOpen: .forkOpen([])
        default: .failed(.other)
        }
    }
}

/// Joining a library on this Mac, from the pasted link until this Mac is a member or the join has ended (credential-sync spec
/// → Enrollment pairing, State machines → Joining).
///
/// The person takes the first steps, in the management session: `join`, `enterCode`, `confirm`, and the last one, `merge`.
/// From the confirmation on the stored enrollment alone says what comes next, and `goOn` does it, one step after another,
/// also after a relaunch and with no window open. A step may take minutes, and meanwhile the person can cancel or a member
/// can remove this Mac. So every change names the state it comes from, and after every call the stored state decides again,
/// whatever the call said.
@Observable
@MainActor
package final class SyncEnrollmentJoin {
    /// The leave that a cancelled join may take is good for a day.
    static let consentDuration: TimeInterval = 24 * 60 * 60

    /// The pairing with the member until this Mac has confirmed. It stays after it has ended, because its phase says why.
    private(set) var pairing: SyncEnrollmentPairing?
    /// Nil while this Mac waits for nothing.
    package internal(set) var state: SyncJoinState?
    /// The person watches it wait, so it asks for news more often.
    var isWatched = false {
        didSet {
            guard isWatched, !oldValue else { return }
            readOldPlan()
            goOn()
        }
    }

    @ObservationIgnored private(set) weak var devices: DeviceCoordinator?
    @ObservationIgnored let sync: SyncServices
    @ObservationIgnored let clock: any DeviceClock
    /// The binding whose library was gone when the join began (`SyncServices.goneBinding`). It ends with the confirmation.
    @ObservationIgnored private var gone: Data?
    var vault: Vault { sync.vault }

    /// The session with the member after this Mac's part of it, until its time is over: the member can still cancel. Its
    /// message is looked for whenever the tip is asked for, and has no time of its own.
    @ObservationIgnored var session: (messenger: DeviceMessenger, attempt: UUID, expiry: Date)?
    /// Ends the open prompt.
    @ObservationIgnored private(set) var cancelPrompt: (() -> Void)?
    @ObservationIgnored var merging: Merge?

    // What `goOn` keeps, in `EnrollmentJoin+Waiting.swift`.
    @ObservationIgnored var steps: Task<Void, Never>?
    @ObservationIgnored var timer: Task<Void, Never>?
    /// Something may have changed since the step that runs read what is stored.
    @ObservationIgnored var isAsked = false
    @ObservationIgnored var reading = Reading()
    /// The permit of the confirmation on its way, and whether none may go now.
    @ObservationIgnored var submission: DeviceSendPermit?
    /// How long CloudKit asked to wait with the next confirmation, whatever comes in between.
    @ObservationIgnored let submissionWait = SyncTransportWait()
    @ObservationIgnored var isCancelling = false

    init(_ devices: DeviceCoordinator, sync: SyncServices, clock: any DeviceClock) {
        (self.devices, self.sync, self.clock) = (devices, sync, clock)
    }

    // MARK: The person's steps

    /// Begins with the link that the other Mac shows. Any other text, and a link that has expired, is refused before
    /// anything is created here. A join that was cancelled before is settled first (`settleCancelledJoin`).
    package func join(linkText: String) async throws {
        let link = try SyncEnrollmentLink(text: linkText)
        dismiss()
        guard clock.now() < link.qrExpiry else { throw PairingQRPayloadError.expired }
        guard let devices, devices.managementSessionIsOpen() else { throw SyncEnrollmentRefusal.devices(.managementRequired) }
        try await settleCancelledJoin()
        // That may have taken long, and the person may have closed the window.
        try Task.checkCancellation()
        let pairing = try devices.beginSyncPairing()
        self.pairing = pairing
        do {
            gone = sync.goneBinding
            if let binding = try vault.requireReadableSyncBinding(), !binding.hasEnded, gone == nil || binding.id != gone {
                throw SyncEnrollmentRefusal.inLibrary
            }
        } catch {
            await pairing.cancel()
            throw error
        }
        pairing.onEnd = { [weak self] in self?.cancelPrompt?() }
        try await pairing.prepare()
        try await pairing.start { messenger, permit, attempt in
            try await messenger.joinSyncEnrollment(linkText: linkText, displayName: devices.environment.displayName(), permit: permit,
                                                   attempt: attempt)
        }
    }

    /// The code that the other Mac shows.
    package func enterCode(_ text: String) async throws {
        guard let pairing else { throw DeviceMessengerError.sessionEnded }
        try await pairing.enterCode(text)
    }

    /// The person confirms, with one system authentication, that this Mac joins that library. A cancelled prompt signs
    /// nothing, and the person may confirm again. The confirmation is stored before anything sends it.
    package func confirm() async throws {
        guard let pairing, let identity = devices?.services?.ownIdentity else { throw DeviceMessengerError.sessionEnded }
        let (result, session) = try await pairing.perform { messenger, _, attempt in
            let reason = ManagementAuthenticationAction.joinSync.reasonKey
            let result = try await messenger.confirmSyncEnrollment(approvalReason: reason, attempt: attempt) { [weak self] request in
                guard let self else { throw DeviceIdentityError.authenticationCancelled }
                let operation = SyncApprovedOperation.enrollmentConfirmation(request.joinerID, transcript: request.transcript)
                return SyncSigningIdentity(base: identity, grant: try await self.ask {
                    try await $0.grant([operation], in: request.libraryID, reason: reason)
                })
            }
            return (result, (messenger, attempt))
        }
        // Nothing suspends from here to the end of the session, so nothing can have ended it.
        do { try store(result, under: pairing.permit) } catch {
            await pairing.cancel()
            throw error
        }
        if let expiry = result.sealedConfirmation?.expiresAt { self.session = (session.0, session.1, expiry) }
        pairing.finish()
        goOn()
    }

    /// The account is the one that the session ran in, since its permit still stands.
    private func store(_ result: SyncEnrollmentResult, under permit: DeviceSendPermit?) throws {
        guard let permit, let accountName = sync.accountName, let sealed = result.sealedConfirmation else {
            throw DeviceMessengerError.sessionEnded
        }
        try permit.checked {
            guard vault.deviceAccess.isVerified(account: accountName) == true else { throw DeviceMessengerError.sessionEnded }
            let waiting = SyncEnrollment.AwaitingAdd(confirmation: sealed, since: clock.now())
            _ = try vault.beginSyncBinding(libraryID: result.libraryID, userRecordName: accountName,
                                           enrollment: SyncEnrollment(result, state: .awaitingAdd(waiting)), replacing: gone)
        }
    }

    /// The person cancels. Before the confirmation is signed the other Mac is told, and nothing is left here. Afterwards it
    /// takes the management session and a system authentication, whose consent is stored and good for one Leave, whenever
    /// the Add is found. Returns once it is stored, and what is left to do needs nobody. While this Mac merges, only the Merge
    /// is taken back, which needs no consent, and the plan is there again.
    func cancel() async throws {
        if let pairing, pairing.isOpen { return await pairing.cancel() }
        if let merging { return await takeBack(merging) }
        guard let asked = try await unfinished(), asked.consentEnds == nil else { return }
        guard devices?.managementSessionIsOpen() == true else { throw VaultError.managementAuthenticationRequired }
        try await ask { try await $0.consent(reason: ManagementAuthenticationAction.cancelSyncJoin.reasonKey) }
        // The confirmation is not sent any more from before the state says so.
        isCancelling = true
        submission?.invalidate()
        defer {
            isCancelling = false
            tryAgain()
        }
        // The prompt may have been open for long, and the Add found meanwhile.
        while let join = try await unfinished(), join.enrollment.transcript == asked.enrollment.transcript, join.consentEnds == nil {
            let consentEnds = clock.now().addingTimeInterval(Self.consentDuration)
            do { try await update(join, to: .cancelled(consentEnds: consentEnds)) } catch is SyncEnrollmentChanged { continue }
            // The step that runs may take minutes yet, and the next one would be the first to show it.
            if let cancelled = try? await unfinished() { show(cancelled) }
            return
        }
    }

    /// Runs one prompt at a time.
    func ask<T: Sendable>(_ body: @escaping @MainActor (SyncSignatureAuthorization) async throws -> T) async throws -> T {
        guard let devices, cancelPrompt == nil else { throw DeviceMessengerError.confirmationInProgress }
        let authorization = SyncSignatureAuthorization(vault: vault, authenticate: devices.environment.authenticate)
        let prompt = Task { try await body(authorization) }
        cancelPrompt = { prompt.cancel() }
        defer { cancelPrompt = nil }
        return try await prompt.value
    }

    // MARK: Before another library

    /// Makes room for another library, before this Mac founds or joins one: both are offered while a cancelled join has not
    /// found its Add. CloudKit has to say that the Add is not there, by a scan that begins now, or the Leave goes first.
    /// Returns at once if no cancelled join is left, and throws why it cannot be settled now. What another account's CloudKit
    /// would have to say is not waited for.
    func settleCancelledJoin() async throws {
        defer { goOn() }
        try sync.endUnfinishedElsewhere()
        while let join = try await unfinished(), join.consentEnds != nil {
            do { try await advance(join, endsWithoutAdd: true) } catch {
                // Another call may have found the Add meanwhile, or have ended it.
                guard try await unfinished() != join else { throw error }
            }
        }
    }

    // MARK: Storage

    /// Off the main actor, because a pass of the coordinator that runs may hold the database.
    func unfinished() async throws -> SyncUnfinishedJoin? { try await Self.unfinished(in: vault) }

    private nonisolated static func unfinished(in vault: Vault) async throws -> SyncUnfinishedJoin? { try vault.unfinishedSyncJoin() }

    func update(_ join: SyncUnfinishedJoin, to next: SyncEnrollment.State) async throws { try await Self.update(join, to: next, in: vault) }

    private nonisolated static func update(_ join: SyncUnfinishedJoin, to next: SyncEnrollment.State, in vault: Vault) async throws {
        try vault.updateSyncEnrollment(join.enrollment.transcript, from: join.enrollment.state, to: next)
    }

    func end(_ join: SyncUnfinishedJoin, libraryIsGone: Bool = false) async throws {
        defer { sync.compare() }
        try await Self.end(join, libraryIsGone: libraryIsGone, in: vault)
    }

    private nonisolated static func end(_ join: SyncUnfinishedJoin, libraryIsGone: Bool, in vault: Vault) async throws {
        try vault.endSyncEnrollment(join.enrollment.transcript, from: join.enrollment.state, libraryIsGone: libraryIsGone)
    }
}
