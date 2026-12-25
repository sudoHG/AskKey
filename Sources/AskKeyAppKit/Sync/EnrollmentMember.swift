import AskKeyDevices
import AskKeyVault
import Foundation

/// Where the member's side of an enrollment stands (credential-sync spec → Enrollment pairing). The views choose what to show.
package enum SyncEnrollmentMemberState: Equatable, Sendable {
    case idle
    /// The library is read, and this Mac's identity and inbox are made ready.
    case preparing
    /// The session is open. `SyncEnrollmentMember.pairing` has its link and codes.
    case pairing
    /// The session ended before the other Mac had confirmed, and nothing was added.
    case sessionEnded(PairingEndReason)
    /// Nothing has begun.
    case refused(SyncEnrollmentMember.Obstacle)
    /// The Mac of this name has confirmed, and its Add is on the way. What it waits for, if it is not being tried now.
    case adding(String, waitingFor: SyncEnrollmentMember.Obstacle?)
    /// No Add is sent any more, and nobody knows yet whether an earlier one is there. What the answer waits for.
    case ending(String, waitingFor: SyncEnrollmentMember.Obstacle?)
    case added(SyncAddedMac)
    case notAdded(String)
    /// The stored enrollment does not open.
    case unreadable
}

/// Adding another Mac from this one, which is a member or founds the library with it (credential-sync spec → State machines →
/// Founding and adding a Mac). There is one enrollment at a time:
///
/// 1. `start` reads the library, or draws the ID of a new one, and shows the link.
/// 2. `consent` asks the system once, for the Mac whose code is in: the Found, if this Mac founds, and the Add.
/// 3. The other Mac's confirmation is stored as the enrollment, and only then leaves the inbox. The session is over.
/// 4. The Found, the Add, and this Mac's head once CloudKit has all that this Mac can send.
///
/// From step 3 on the App can stop anywhere, and `resume` goes on. While the consent stands, every fetch tries again by
/// itself. Without one it looks only whether the Add is there.
@Observable
@MainActor
package final class SyncEnrollmentMember {
    /// Why nothing begins, or what the enrollment waits for.
    package enum Obstacle: Error, Equatable, Sendable {
        case enrollment(SyncEnrollmentRefusal)
        case library(SyncAddRefusal)
        /// Sync does not run here now (`SyncServices.state`).
        case unavailable(SyncServicesState)
        /// The library could not be read, or the statement not sent.
        case failed(SyncTransportError)
        /// This Mac's keys do not sign, and going on changes nothing about it.
        case identity(DeviceIdentityError)
        /// Only the person can go on, with `resume`: the App was started again, or the consent has ended.
        case needsConsent
    }

    fileprivate struct Consent {
        let joiner: SyncEnrollmentJoiner
        let headID: SyncID
        let allowRemote: Bool
        let grant: SyncSignatureGrant
    }

    /// One session, from `start` until its confirmation is stored or the person closes it. A call that comes back late, from
    /// CloudKit or from the system's prompt, finds its own here and never the next one.
    @Observable
    @MainActor
    final class Session {
        /// Nil once it has ended, because its codes are in there.
        private(set) var pairing: SyncEnrollmentPairing?
        fileprivate(set) var step = SyncEnrollmentMemberState.preparing
        /// The library that this Mac founds with it. It is stored nowhere before the other Mac has confirmed.
        @ObservationIgnored fileprivate var founding: SyncFounding?
        /// When its enrollment is over.
        @ObservationIgnored fileprivate var deadline = Date.distantPast
        @ObservationIgnored fileprivate var isAsking = false
        @ObservationIgnored fileprivate var consent: Consent?
        /// Its enrollment is stored, and has the consent.
        @ObservationIgnored fileprivate var isStored = false

        fileprivate init(_ pairing: SyncEnrollmentPairing) {
            self.pairing = pairing
            pairing.onEnd = { self.hasEnded() }
        }

        private func hasEnded() {
            consent?.grant.end()
            consent = nil
            if let pairing, step == .preparing || step == .pairing { step = .sessionEnded(pairing.endReason) }
            pairing = nil
        }
    }

    private var session: Session?
    /// Names the `start` that waits for a cancelled join to be settled, before there is a session.
    private var settling: UUID?
    /// The open session. Its phase says what to show, and it takes the codes.
    var pairing: SyncEnrollmentPairing? { session?.pairing }
    /// What there is to say without an enrollment and a session.
    private var step = SyncEnrollmentMemberState.idle
    /// The enrollment, as it is stored.
    private var stored: SyncEnrollment?
    private var obstacle: Obstacle?

    @ObservationIgnored private weak var devices: DeviceCoordinator?
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    @ObservationIgnored private let sync: SyncServices
    /// What the person has consented to for the stored enrollment, in this run of the App.
    @ObservationIgnored private var grant: SyncSignatureGrant?
    @ObservationIgnored private var run: Task<Void, Never>?
    /// Counts them, because one may still be in its last step when the next begins.
    @ObservationIgnored private var runs = 0
    @ObservationIgnored private var runsAgain = false

    private var vault: Vault { environment.vault }
    private var now: Date { environment.backend?.clock.now() ?? Date() }

    init(_ devices: DeviceCoordinator, sync: SyncServices) {
        (self.devices, environment, self.sync) = (devices, devices.environment, sync)
        sync.onCompare = { [weak self] in await self?.readStored() }
        sync.onStatusChange = { [weak self] in self?.review() }
    }

    package var state: SyncEnrollmentMemberState {
        guard let stored else { return settling == nil ? session?.step ?? step : .preparing }
        return stored.isClosed ? .ending(stored.joinerName, waitingFor: obstacle) : .adding(stored.joinerName, waitingFor: obstacle)
    }

    /// The person has read what became of the last one.
    func dismiss() {
        guard pairing == nil else { return }
        (session, settling) = (nil, nil)
        if step != .unreadable { step = .idle }
    }

    // MARK: The session

    /// Shows a link, or says why none is shown. On a Mac in no library it names the one that is founded with the other Mac. A
    /// join that was cancelled here is settled first.
    package func start() async {
        guard let devices, pairing == nil, stored == nil, settling == nil else { return }
        let pairing: SyncEnrollmentPairing
        do {
            if devices.managementSessionIsOpen(), try SyncEnrollmentRefusal.reading({ try vault.unfinishedSyncJoin() })?.consentEnds != nil {
                guard try await settleCancelledJoin() else { return }
            }
            pairing = try devices.beginSyncPairing()
        } catch {
            (session, step) = (nil, .refused(Obstacle(error)))
            return
        }
        let session = Session(pairing)
        self.session = session
        do {
            try await pairing.prepare()
            let name = environment.displayName(), libraryID = try await library(of: session, foundedBy: name)
            let link = try await pairing.start { messenger, permit, attempt in
                try await messenger.startSyncEnrollment(libraryID: libraryID, displayName: name, permit: permit, attempt: attempt) { [weak self] in
                    guard let self else { throw DeviceMessengerError.sessionEnded }
                    try await self.confirmed($0, in: session)
                }
            }
            session.deadline = SyncEnrollmentDerivation.deadline(qrExpiry: link.qrExpiry)
            if session.step == .preparing { session.step = .pairing }
        } catch {
            if error as? DeviceMessengerError != .sessionEnded { session.step = .refused(Obstacle(error)) }
            await pairing.cancel()
        }
    }

    /// CloudKit has to say that this Mac is not on the other library's list, or this Mac leaves that first. It goes on also once
    /// the person has closed this, and then the answer, false, begins nothing.
    private func settleCancelledJoin() async throws -> Bool {
        let wait = UUID()
        (session, step, settling) = (nil, .idle, wait)
        let answer: Result<Void, any Error>
        do { answer = .success(try await devices?.syncJoin?.settleCancelledJoin() ?? ()) } catch { answer = .failure(error) }
        guard settling == wait else { return false }
        settling = nil
        try answer.get()
        return true
    }

    /// The management session has ended. An open session hears of it from its pairing.
    func managementSessionEnded() { settling = nil }

    /// This Mac's library, once it is read to its end and can take another member, or a new one.
    private func library(of session: Session, foundedBy name: String) async throws -> SyncID {
        if let binding = try vault.syncBinding(), binding.isMember, let libraryID = SyncID(rawValue: binding.libraryID) {
            if let refusal = try await sync.withCoordinator({ try await $0.refusalToAdd(reads: true) }) { throw refusal }
            return libraryID
        }
        let founding = try sync.newFounding(named: name)
        session.founding = founding
        return founding.libraryID
    }

    /// The person consents to the Mac whose code is in: it will read every credential. `allowRemote` is the answer to Use Allow
    /// from other Macs, and counts only when this Mac founds. Code 2 is shown from then on, and nobody is asked again.
    package func consent(allowRemote: Bool) async throws {
        guard let session, let pairing = session.pairing else { throw DeviceMessengerError.sessionEnded }
        guard !session.isAsking, session.consent == nil else { throw DeviceMessengerError.confirmationInProgress }
        session.isAsking = true
        defer { session.isAsking = false }
        let joiner = try await pairing.perform { messenger, _, _ in
            guard let joiner = await messenger.syncEnrollmentJoiner else { throw DeviceMessengerError.codeRequired }
            return joiner
        }
        let founding = session.founding
        // Before anybody is asked. Whether it still holds, the Add asks again.
        if founding == nil, let refusal = try await sync.withCoordinator({ try await $0.refusalToAdd(joiner.card, reads: false) }) {
            throw refusal
        }
        guard let libraryID = try founding?.libraryID ?? vault.syncBinding().flatMap({ SyncID(rawValue: $0.libraryID) }) else {
            throw DeviceMessengerError.sessionEnded
        }
        let headID = SyncID.random()
        let grant = try await authorize(joiner.card, joiner.displayName, joiner.transcript, headID: headID, founding: founding, in: libraryID,
                                        deadline: session.deadline)
        guard pairing.isOpen else {
            grant.end()
            throw DeviceMessengerError.sessionEnded
        }
        session.consent = Consent(joiner: joiner, headID: headID, allowRemote: allowRemote, grant: grant)
        do {
            try await pairing.perform { messenger, _, _ in try await messenger.acceptSyncEnrollmentConsent(toAdd: joiner) }
        } catch {
            // The other Mac has confirmed meanwhile, which ended the session.
            if session.isStored { return }
            grant.end()
            session.consent = nil
            throw error
        }
    }

    /// The other Mac's verified confirmation. What is stored here is all that is left of it once this returns, and the session's
    /// end undoes nothing.
    private func confirmed(_ result: SyncEnrollmentResult, in session: Session) throws {
        if stored?.transcript == result.transcript { return }
        guard let pairing = session.pairing, let consent = session.consent, consent.joiner.transcript == result.transcript else {
            throw DeviceMessengerError.sessionEnded
        }
        let enrollment = SyncEnrollment(result, state: .appending(.init(confirmation: result.confirmation.bytes, headID: consent.headID)))
        if let founding = session.founding {
            try sync.begin(founding, allowRemote: consent.allowRemote, enrollment: enrollment)
        } else {
            try vault.beginSyncEnrollment(enrollment)
        }
        (stored, obstacle, grant) = (enrollment, nil, consent.grant)
        (session.consent, session.isStored) = (nil, true)
        (self.session, step) = (nil, .idle)
        go(asks: false)
        pairing.finish()
    }

    // MARK: The enrollment

    /// The person goes on with the enrollment, in the management session. The system is asked only if the Found or the Add is
    /// not on the chain and the consent has ended.
    func resume() async {
        while let run { await run.value }
        if stored != nil { await go(asks: true).value }
    }

    /// The person cancels. Once the other Mac has confirmed, nothing is signed or sent from here on, and `state` says whether
    /// the Add was there already. Without CloudKit's answer it stays at `ending`, and each fetch asks again.
    func cancel() async {
        settling = nil
        if let pairing {
            (session, step) = (nil, .idle)
            return await pairing.cancel()
        }
        guard let stored else { return }
        do { try close(stored) } catch { return obstacle = Obstacle(error) }
        while let run { await run.value }
        if self.stored != nil { await go(asks: false).value }
    }

    /// No Add from here on, and a clock that is set back changes nothing about it.
    private func close(_ enrollment: SyncEnrollment) throws {
        endConsent()
        guard case .appending(var state) = enrollment.state, !state.isClosed else { return }
        state.isClosed = true
        do {
            try vault.updateSyncEnrollment(enrollment.transcript, from: enrollment.state, to: .appending(state))
            stored = try Self.enrollment(in: vault)
        } catch is SyncEnrollmentChanged {
            // It has ended meanwhile, and the run that ended it says how.
        }
    }

    /// A fetch or a send has ended, so the Add may be there, or what it waited for may be over.
    private func review() {
        if run != nil { runsAgain = true } else if stored != nil { go(asks: false) }
    }

    @discardableResult
    private func go(asks: Bool) -> Task<Void, Never> {
        // While it runs with a consent, or for one, the management session does not expire for idleness. Between two runs it may.
        let hold = asks || grant?.isLive == true ? SessionPolicy.holdIdleExpiry() : nil
        runs += 1
        let number = runs
        let run = Task {
            defer { hold?.release() }
            await advance(asks: asks)
            while number == runs, runsAgain, stored != nil {
                runsAgain = false
                await advance(asks: false)
            }
            if number == runs { (self.run, runsAgain) = (nil, false) }
        }
        self.run = run
        return run
    }

    private func advance(asks: Bool) async {
        while await tryOnce(asks: asks) {}
    }

    /// True if another try decides on something else: the enrollment is closed now, or the consent is over. Neither comes twice.
    private func tryOnce(asks: Bool) async -> Bool {
        do {
            guard let enrollment = try Self.enrollment(in: vault) else {
                forget()
                return false
            }
            if !enrollment.isClosed, enrollment.isInLastHour(at: now) {
                try close(enrollment)
                return true
            }
            switch enrollment.isClosed ? try await settle(enrollment) : try await add(enrollment, asks: asks) {
            case .added(let mac):
                end(as: .added(mac))
                // The Add names this Mac's next head, which goes at the end of a send cycle, so one starts.
                await sync.running?.schedule?.localChange()
                return false
            case .gone:
                end(as: enrollment.isClosed ? .notAdded(enrollment.joinerName) : .idle)
                return false
            case .refused(.tooLate) where !enrollment.isClosed:
                try close(enrollment)
                return true
            case .refused(let refusal): obstacle = .library(refusal)
            case .ready: obstacle = .needsConsent
            }
        } catch { obstacle = Obstacle(error) }
        // A consent signs once for each place on the chain, also if what it signed could not be stored. Then it is of no more
        // use, and the person gives another one.
        guard obstacle == .needsConsent, let grant else { return false }
        let wasLive = grant.isLive
        endConsent()
        return asks && wasLive
    }

    /// The Found if it is still to do, then the Add.
    private func add(_ enrollment: SyncEnrollment, asks: Bool) async throws -> SyncCoordinator.AddStep {
        if try vault.unfinishedSyncFounding() != nil {
            guard asks || grant?.isLive == true else { throw Obstacle.needsConsent }
            obstacle = nil
            try await sync.resumeFounding { try await self.consent(to: enrollment, founding: $0, asks: asks) }
        }
        return try await sync.withCoordinator { coordinator in
            // What held it back may be over by now, and only a read shows that to the person who goes on.
            if asks || self.grant?.isLive != true {
                let step = try await coordinator.reviewAdd(enrollment.transcript, reads: asks)
                guard asks, step == .ready else { return step }
            }
            self.obstacle = nil
            let grant = try await self.consent(to: enrollment, founding: nil, asks: asks)
            return try await coordinator.add(enrollment.transcript, approvedBy: grant)
        }
    }

    /// Nothing is signed any more, and what CloudKit has says how it ended.
    private func settle(_ enrollment: SyncEnrollment) async throws -> SyncCoordinator.AddStep {
        if try vault.unfinishedSyncFounding() != nil {
            // Only a member appends an Add, so there is none. Without the Found in CloudKit there is no library either.
            if try await sync.endFounding() { return .gone }
            if try vault.unfinishedSyncFounding() != nil {
                try vault.endSyncEnrollment(enrollment.transcript, from: enrollment.state)
                return .gone
            }
        }
        return try await sync.withCoordinator { try await $0.endAdd(enrollment.transcript) }
    }

    /// The consent that stands, or a new one.
    private func consent(to enrollment: SyncEnrollment, founding: SyncFounding?, asks: Bool) async throws -> SyncSignatureGrant {
        if let grant, grant.isLive { return grant }
        guard asks, case .appending(let state) = enrollment.state else { throw Obstacle.needsConsent }
        let grant = try await authorize(enrollment.joinerCard, enrollment.joinerName, enrollment.transcript, headID: state.headID,
                                        founding: founding, in: enrollment.libraryID, deadline: enrollment.deadline)
        // Cancelled while the system asked.
        guard let stored, stored.transcript == enrollment.transcript, !stored.isClosed else {
            grant.end()
            throw SyncAddRefusal.tooLate
        }
        self.grant = grant
        return grant
    }

    /// One system authentication for the Add of exactly this Mac, and for the Found before it. It covers nothing in the
    /// deadline's last hour.
    private func authorize(_ card: DeviceCard, _ name: String, _ transcript: SyncDigest, headID: SyncID, founding: SyncFounding?,
                           in libraryID: SyncID, deadline: Date) async throws -> SyncSignatureGrant {
        let member = SyncStatement.Member(card: card, headID: headID, displayName: name)
        let add = SyncApprovedOperation.add(member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: transcript))
        guard let clock = environment.backend?.clock else { throw DeviceMessengerError.sessionEnded }
        return try await SyncSignatureAuthorization(vault: vault, authenticate: environment.authenticate)
            .grant(Set([founding?.operation, add].compactMap { $0 }), in: libraryID,
                   until: SyncEnrollmentDerivation.lastHour(before: deadline), clock: clock,
                   reason: ManagementAuthenticationAction.addSyncMac.reasonKey)
    }

    // MARK: What is stored

    /// Whether there is an enrollment at all: after a launch, a reset or an erase. The runs of this read for themselves.
    private func readStored() async {
        guard run == nil else { return }
        let before = stored, vault = vault, result = await SyncServices.stored { try Self.enrollment(in: vault) }
        guard run == nil, stored == before else { return }
        switch result {
        case .success(let enrollment?):
            if enrollment != stored { (stored, obstacle) = (enrollment, enrollment.isClosed || grant?.isLive == true ? nil : .needsConsent) }
            if step == .unreadable { step = .idle }
        case .failure(SyncStorageError.rowRefused): end(as: .unreadable)
        // The library was opened again meanwhile, say. That says nothing about the enrollment, so it and its consent stay.
        case .failure(let error) where !(error is SyncStorageError || error is VaultError): break
        case .success(nil), .failure: forget()
        }
    }

    /// The one that this Mac adds another with. What a joining Mac keeps is its own flow's.
    private nonisolated static func enrollment(in vault: Vault) throws -> SyncEnrollment? {
        guard let enrollment = try vault.syncEnrollment(), case .appending = enrollment.state else { return nil }
        return enrollment
    }

    private func forget() {
        if stored != nil || step == .unreadable { end(as: .idle) }
    }

    /// Nothing is stored any more, and the consent to it covers nothing.
    private func end(as step: SyncEnrollmentMemberState) {
        endConsent()
        (stored, obstacle, self.step) = (nil, nil, step)
    }

    private func endConsent() {
        grant?.end()
        grant = nil
    }
}

extension SyncEnrollment {
    /// No Add is signed or sent any more.
    var isClosed: Bool {
        guard case .appending(let state) = state else { return false }
        return state.isClosed
    }
}

extension SyncEnrollmentPairing {
    /// Why it ended. Whatever ended it from outside counts as a cancel.
    var endReason: PairingEndReason {
        if case .ended(let reason)? = phase { reason } else { .cancelled }
    }
}

extension SyncEnrollmentMember.Obstacle {
    init(_ error: any Error) {
        self = switch error {
        case let obstacle as Self: obstacle
        case let refusal as SyncEnrollmentRefusal: .enrollment(refusal)
        case let refusal as SyncAddRefusal: .library(refusal)
        case let unavailable as SyncUnavailable: .unavailable(unavailable.state)
        case SyncCoordinatorError.forkOpen: .library(.forkOpen)
        case SyncCoordinatorError.needsNewerVersion: .library(.needsNewerVersion)
        case SyncCoordinatorError.epochKeyMissing: .library(.keyMissing)
        case let error as SyncTransportError: .failed(error)
        // The link goes through the inbox.
        case DeviceTransportError.networkUnavailable, DeviceTransportError.connectionLost: .failed(.networkUnavailable)
        case DeviceTransportError.rateLimited(let wait): .failed(.rateLimited(retryAfter: wait))
        // The prompt was cancelled or did not succeed, the consent covers nothing more, or the management session has ended.
        case DeviceIdentityError.authenticationCancelled, DeviceIdentityError.authenticationFailed,
             VaultError.managementAuthenticationRequired: .needsConsent
        case let error as DeviceIdentityError: .identity(error)
        default: .failed(.other)
        }
    }
}
