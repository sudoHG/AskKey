import AskKeyDevices
import AskKeyVault
import Foundation

/// Why no enrollment begins on this Mac now, on either side.
package enum SyncEnrollmentRefusal: Error, Equatable, Sendable {
    /// The management session, this Mac's identity, its iCloud account or its inbox.
    case devices(PairingStartFailure)
    /// Another one or a restore is open, or one waits for its end (`Vault.syncEnrollment`).
    case enrollmentOpen
    /// A founding or a join has begun and not finished (`SyncServicesState.unfinished`).
    case unfinished
    /// What is stored about the library or the enrollment does not open.
    case unreadable
    /// This Mac is a member of a library, so it joins no other one as long as that is in iCloud.
    case inLibrary

    /// Reads what is stored about the library or the enrollment, and refuses if that does not open.
    static func reading<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch SyncStorageError.rowRefused { throw Self.unreadable } catch is SyncStorageError {
            throw Self.devices(.storageUnavailable)
        }
    }
}

/// One pairing session with another Mac, as the App drives it on either side (credential-sync spec → Enrollment pairing). The
/// flow that began it takes the steps of its side through `perform`, and what follows kind 3 is that flow's alone.
///
/// There is one at a time, `DeviceCoordinator.syncPairing`. Before kind 3 it ends with the management session, the device
/// services and the iCloud account, and by its own time, also while nothing can be fetched. Every call acts on this session
/// alone and throws `sessionEnded` once it has ended, so what a call waited for never reaches another one.
@Observable
@MainActor
package final class SyncEnrollmentPairing {
    /// Nil until the session has begun. Codes are in here alone. The last one stays after the session has ended.
    package private(set) var phase: SyncEnrollmentPhase?
    private(set) var isOpen = true

    @ObservationIgnored private weak var devices: DeviceCoordinator?
    /// Both from `prepare` on. The permit is the one that the session begins with, and everything it sends goes under it.
    @ObservationIgnored private(set) var permit: DeviceSendPermit?
    @ObservationIgnored private var messenger: DeviceMessenger?
    /// Names the session to the messenger, which holds one at a time.
    @ObservationIgnored private let attempt = UUID()
    @ObservationIgnored private var hold: SessionExpiryHold?
    /// Called once, when it has ended for whatever reason, and then let go.
    @ObservationIgnored var onEnd: (@MainActor () -> Void)?

    fileprivate init(_ devices: DeviceCoordinator) {
        self.devices = devices
        // An open sheet keeps the management session from expiring for idleness.
        hold = SessionPolicy.holdIdleExpiry()
    }

    // MARK: Steps

    /// This Mac's identity, which is created if there is none, then the account, and the inbox with its subscriptions. If one
    /// is missing it ends, and says which.
    func prepare() async throws {
        do {
            guard isOpen, let devices else { throw DeviceMessengerError.sessionEnded }
            let (messenger, permit) = try await devices.openServices(for: self)
            guard isOpen else { throw DeviceMessengerError.sessionEnded }
            (self.messenger, self.permit) = (messenger, permit)
        } catch {
            end()
            throw error
        }
    }

    /// Begins the session: `startSyncEnrollment` on the member, `joinSyncEnrollment` on the joining Mac, each for the
    /// `attempt` it is given. From then on the inbox is fetched once a second.
    func start<T: Sendable>(_ begin: @MainActor (DeviceMessenger, DeviceSendPermit, _ attempt: UUID) async throws -> T) async throws -> T {
        do {
            let answer = try await perform(begin)
            startPolling()
            return answer
        } catch {
            end()
            // It may have begun there after it was cancelled here.
            await messenger?.cancelSyncEnrollment(attempt: attempt)
            throw error
        }
    }

    /// The code the person typed: code 1 on the member, code 2 on the joining Mac.
    package func enterCode(_ text: String) async throws {
        try await perform { messenger, _, attempt in try await messenger.enterSyncEnrollmentCode(text, attempt: attempt) }
    }

    /// One step of either side. It throws `sessionEnded` if the session ended before or during it, whatever the step returned.
    @discardableResult
    func perform<T: Sendable>(_ step: @MainActor (DeviceMessenger, DeviceSendPermit, _ attempt: UUID) async throws -> T) async throws -> T {
        guard isOpen, let messenger, let permit else { throw DeviceMessengerError.sessionEnded }
        do {
            let answer = try await step(messenger, permit, attempt)
            await readPhase()
            guard isOpen else { throw DeviceMessengerError.sessionEnded }
            return answer
        } catch {
            // A third wrong code has ended it, say.
            await readPhase()
            throw error
        }
    }

    // MARK: The end

    /// The person cancels, or closes the sheet. Before kind 3 the other Mac is told.
    func cancel() async {
        guard end(as: .cancelled) else { return }
        await messenger?.cancelSyncEnrollment(attempt: attempt)
    }

    /// Kind 3 is stored, so its flow takes over, and nothing is sent. The member says so while it still handles that message:
    /// the fetch that brought it goes on, and lets the inbox delete it.
    func finish() { end() }

    /// The device services close, or the gate has: nothing can be sent.
    func abandon() { end(as: .cancelled) }

    func managementSessionEnded() { Task { await cancel() } }

    /// `reason` is what the phase says from here on, also to `onEnd`, if a session had begun.
    @discardableResult
    private func end(as reason: PairingEndReason? = nil) -> Bool {
        guard isOpen else { return false }
        isOpen = false
        if let reason, phase != nil { phase = .ended(reason) }
        hold?.release()
        if devices?.syncPairing === self { devices?.syncPairing = nil }
        let tell = onEnd
        onEnd = nil
        tell?()
        return true
    }

    // MARK: Polling

    private func startPolling() {
        guard isOpen, let devices, devices.environment.automaticPolling else { return }
        let sleep = devices.environment.sleep
        Task { [weak self] in
            while let self, self.isOpen {
                await self.tick()
                try? await sleep(DeviceCoordinator.pairingPollInterval)
            }
        }
    }

    /// Fetches the inbox. The session's own times, its expiry above all, count also when that is not possible.
    func tick() async {
        guard isOpen, let devices else { return }
        guard devices.managementSessionIsOpen() else { return await cancel() }
        await devices.refresh()
        await messenger?.advanceSyncEnrollmentTimers()
        await readPhase()
    }

    private func readPhase() async {
        guard let messenger else { return }
        let phase = await messenger.syncEnrollmentPhase(of: attempt)
        guard isOpen else { return }
        // The messenger lets go of a session only once it is over.
        guard let phase else { return self.phase == nil ? () : abandon() }
        self.phase = phase
        if case .ended = phase { end() }
    }
}

extension DeviceCoordinator {
    /// Reserves the one pairing session with another Mac, on either side, or says why none begins. What a side needs of the
    /// library is its own to check.
    func beginSyncPairing() throws -> SyncEnrollmentPairing {
        guard managementSessionIsOpen() else { throw SyncEnrollmentRefusal.devices(.managementRequired) }
        guard syncPairing == nil, syncRestore == nil else { throw SyncEnrollmentRefusal.enrollmentOpen }
        try SyncEnrollmentRefusal.reading {
            if try vault.requireReadableSyncBinding()?.state == .joining { throw SyncEnrollmentRefusal.unfinished }
            // One in a library that is gone ends with its binding.
            if try vault.syncEnrollment() != nil, sync?.goneBinding == nil { throw SyncEnrollmentRefusal.enrollmentOpen }
        }
        let pairing = SyncEnrollmentPairing(self)
        syncPairing = pairing
        return pairing
    }

    fileprivate func openServices(for pairing: SyncEnrollmentPairing) async throws -> (DeviceMessenger, DeviceSendPermit) {
        try await withOpenServices(while: { pairing.isOpen }) { services in
            let permit = try vault.deviceAccess.permit()
            do { _ = try await services.inbox.prepareInbox(permit: permit) } catch {
                throw SyncEnrollmentRefusal.devices(.iCloudUnavailable)
            }
            return (services.messenger, permit)
        }
    }

    /// Runs `body` with this Mac's services, whose identity is created if there is none, and a verified account, for a flow
    /// that is still open. Otherwise it throws why, or `sessionEnded`.
    func withOpenServices<T>(while isOpen: () -> Bool, _ body: (DeviceServices) async throws -> T) async throws -> T {
        var failure: PairingStartFailure?
        do {
            if let failure = await storedServicesFailure() { throw SyncEnrollmentRefusal.devices(failure) }
            guard try await openServicesCreatingIdentity(while: isOpen, orFail: { failure = $0 }), let services else {
                throw SyncEnrollmentRefusal.devices(failure ?? .accountUnavailable(account))
            }
            if account != .available { await refreshAccount() }
            guard isOpen() else { throw DeviceMessengerError.sessionEnded }
            guard account == .available else { throw SyncEnrollmentRefusal.devices(.accountUnavailable(account)) }
            return try await body(services)
        } catch where !isOpen() {
            // Closed meanwhile, whatever that made of the step.
            throw DeviceMessengerError.sessionEnded
        } catch let refusal as SyncEnrollmentRefusal {
            throw refusal
        } catch {
            throw SyncEnrollmentRefusal.devices(startFailure(for: error))
        }
    }
}
