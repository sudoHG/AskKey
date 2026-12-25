import AskKeyDevices
import AskKeyVault
import Foundation

/// *Restore from iCloud…* as the App drives it (credential-sync spec → Recovery key, rotation and restore). The steps, and what
/// a stop after each leaves:
///
/// 1. The library that the key opens is read, and the person sees what a restore would do. Nothing.
/// 2. One system authentication, and the library is read again. If anything about it or about this Mac has changed, there is
///    a new preview instead. Nothing.
/// 3. `Vault.commitSyncRestore`, one transaction: this Mac has the library's credentials in place of its own, and the
///    founding of a new library has begun.
/// 4. The founding goes on under the same consent (`Founding.swift`). It can stop anywhere, and `proceed` goes on with it,
///    after a relaunch in a flow that starts there.
///
/// There is one at a time, `DeviceCoordinator.syncRestore`. It ends with the management session, the device services and the
/// iCloud account. A closed gate ends only what runs: the phase before it is back, with the key and the choices. It keeps the
/// management session open while a step runs, and for ten minutes after the person has done something.
@Observable
@MainActor
final class SyncRestoreFlow: Identifiable {
    enum Phase: Equatable {
        /// Waits for the recovery key, in `key`.
        case key
        /// The library is looked for, or read.
        case reading
        /// The person picks a side, with `choose`. Nobody has to authenticate for it.
        case fork(SyncOpenFork)
        /// The key opens this library. `showPreview` goes on.
        case library(SyncRestorePreview)
        /// What `restore` does. `hasChanged`: something is different since the person asked for that, so it did nothing.
        case preview(SyncRestorePreview, hasChanged: Bool)
        /// The system authentication, and then the library is read again. Both may take minutes.
        case checking(SyncRestorePreview)
        /// What is here is replaced. The person cannot stop this any more.
        case replacing
        /// It has been, and the new library is founded.
        case founding
        /// The founding waits for `proceed`.
        case foundingStopped
        /// This Mac is a member of the new library, and still offers a recovery key for it
        /// (`SyncBindingPayload.offersRecoveryKey`).
        case restored
        /// Closed by the person, or by one of the others.
        case ended(End)
    }

    enum End: Equatable { case closed, managementSessionEnded, accountChanged }

    /// Why the last step came to nothing. Nobody has to be told that they have cancelled it, or the system authentication.
    enum Failure: Error, Equatable {
        /// This is no recovery key: the person has mistyped it.
        case malformedKey
        /// It opens no library of this iCloud account.
        case doesNotOpen
        /// It was replaced or removed on this date.
        case keyEnded(Date)
        case needsNewerVersion
        case nothingToRestore
        case refused(SyncEnrollmentRefusal)
        /// Sync does not run here now (`SyncServices.state`).
        case unavailable(SyncServicesState)
        /// A cancelled join waits for this first (`SyncEnrollmentJoin.settleCancelledJoin`).
        case joining(SyncJoinObstacle)
        /// The system authentication did not succeed.
        case notAuthenticated
        /// What CloudKit or the network last answered. `stalePermit`: the gate has closed meanwhile.
        case failed(SyncTransportError)
        /// Something on this Mac, as its storage or its Keychain.
        case other
    }

    /// The Vault's own session ends after five minutes.
    static let renewalInterval: TimeInterval = 60
    /// After so many intervals in which the person did nothing and nothing ran, the management session is kept no longer.
    static let idleLimit = 10

    private(set) var phase: Phase
    private(set) var failure: Failure?
    /// The recovery key as the person types it. It stays until this Mac's credentials are replaced or the flow ends.
    var key = ""

    /// Whether `cancel` stops what runs.
    var isCancellable: Bool {
        switch phase {
        case .reading, .checking: true
        default: false
        }
    }

    private var isRunning: Bool {
        switch phase {
        case .reading, .checking, .replacing, .founding: true
        default: false
        }
    }

    @ObservationIgnored private weak var devices: DeviceCoordinator?
    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let renameSuffix: @Sendable (_ mac: String, _ number: Int) -> String
    @ObservationIgnored private var hold: SessionExpiryHold?
    @ObservationIgnored private var idleIntervals = 0
    @ObservationIgnored private var reader: SyncRestoreReader?
    /// The account whose libraries it reads, or in which the new one is founded.
    @ObservationIgnored private var accountName: String?
    /// The preview for which the person has asked, and authenticated, last.
    @ObservationIgnored private var asked: SyncRestorePreview?
    @ObservationIgnored private var grant: SyncSignatureGrant?
    @ObservationIgnored private var step: Task<Void, Never>?

    /// `accountName` is that of the founding that a restore has left.
    fileprivate init(_ devices: DeviceCoordinator, sync: SyncServices, at phase: Phase, accountName: String?,
                     renameSuffix: @escaping @Sendable (_ mac: String, _ number: Int) -> String) {
        (self.phase, self.accountName) = (phase, accountName)
        (self.devices, self.sync, self.renameSuffix) = (devices, sync, renameSuffix)
        hold = SessionPolicy.holdIdleExpiry()
        keepSession()
    }

    // MARK: The person's steps

    /// Finds the library that `key` opens. A typo is said before anything begins.
    func find() async {
        guard phase == .key else { return }
        let text = key
        await run(.reading) { [self] in
            do { _ = try BackupRecoveryKey(parsing: text) } catch { throw Failure.malformedKey }
            asked = nil
            show(try await answer { try await openReader().find(text) })
        }
    }

    /// The person picks this side of the fork.
    func choose(_ branch: SyncForkBranch) async {
        guard case .fork = phase, let reader else { return }
        await run(.reading) { [self] in show(try await answer { try await reader.choose(branch) }) }
    }

    func showPreview() {
        guard case .library(let preview) = phase, noteActivity() else { return }
        (phase, failure) = (.preview(preview, hasChanged: false), nil)
    }

    /// Replaces this Mac's credentials, as the preview says, and founds the new library.
    func restore() async {
        guard case .preview(let preview, _) = phase, let reader else { return }
        guard preview.credentials > 0 else { return failure = .nothingToRestore }
        await run(.checking(preview)) { [self] in
            guard let devices, let session = sync.vault.managementSessionID else { throw VaultError.managementAuthenticationRequired }
            let founding = try sync.newFounding(named: devices.environment.displayName())
            let grant = try await authorize(.restoreSyncedLibrary, founding)
            var isReplaced = false
            defer { if !isReplaced { grant.end() } }
            asked = preview
            let now = try await answer { try await reader.readAgain() }
            guard case .preview(let current, isChanged: false) = now, current.isSame(as: preview) else { return show(now) }
            phase = .replacing
            do {
                defer { if case .ended = phase { stop() } }
                try await reader.commit(current, founding: founding, session: session, renameSuffix: renameSuffix)
            } catch SyncMergeError.changed {
                // An agent, or the person, has changed something here since.
                return show(try await answer { try await reader.lookAgain() })
            }
            // Ended meanwhile: the founding waits.
            guard phase == .replacing else { return }
            (isReplaced, self.grant, key) = (true, grant, "")
        }
        if phase == .replacing { await found() }
    }

    /// Goes on with the founding that has stopped. The system asks again if the consent has ended.
    func proceed() async {
        guard phase == .foundingStopped else { return }
        await found()
    }

    /// Stops what runs, if it can be stopped, and goes back to where it came from.
    func cancel() { if isCancellable { step?.cancel() } }

    /// The sheet is closed. If this Mac's credentials were replaced, or are just being, the founding waits for another flow.
    func close() { end(.closed) }

    // MARK: Steps

    /// Runs one step at a time. If it fails or is cancelled, the phase before it is back.
    private func run(_ next: Phase, _ body: @escaping @MainActor () async throws -> Void) async {
        guard noteActivity() else { return }
        let before = phase
        (phase, failure) = (next, nil)
        let step = Task {
            do { try await body() } catch {
                if case .ended = phase { return }
                (phase, failure) = (before, Task.isCancelled ? nil : Failure(error))
            }
        }
        self.step = step
        await step.value
    }

    /// Nothing that ended or was cancelled meanwhile has an answer.
    private func answer<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let answer = try await body()
        try Task.checkCancellation()
        return answer
    }

    private func show(_ answer: SyncRestoreAnswer) {
        switch answer {
        case .doesNotOpen: (phase, failure) = (.key, .doesNotOpen)
        case .keyEnded(let date): (phase, failure) = (.key, .keyEnded(date))
        case .needsNewerVersion: (phase, failure) = (.key, .needsNewerVersion)
        case .fork(let fork): phase = .fork(fork)
        case .preview(let preview, let isChanged):
            phase = asked.map { .preview(preview, hasChanged: isChanged || !$0.isSame(as: preview)) } ?? .library(preview)
        }
    }

    /// The reader of this flow, with this Mac's identity and account ready. It is made once, and again if it was stopped since.
    private func openReader() async throws -> SyncRestoreReader {
        if let reader, sync.reader === reader { return reader }
        guard let devices else { throw CancellationError() }
        try await devices.withOpenServices(while: { !Task.isCancelled }) { _ in }
        do { try await devices.syncJoin?.settleCancelledJoin() } catch { throw Failure.joining(SyncJoinObstacle(error)) }
        try Task.checkCancellation()
        let reader = try await sync.startReading()
        guard !Task.isCancelled else {
            sync.stopReading()
            throw CancellationError()
        }
        (self.reader, accountName) = (reader, sync.accountName)
        return reader
    }

    private func authorize(_ action: ManagementAuthenticationAction, _ founding: SyncFounding) async throws -> SyncSignatureGrant {
        guard let devices else { throw CancellationError() }
        let authorization = SyncSignatureAuthorization(vault: sync.vault, authenticate: devices.environment.authenticate)
        return try await authorization.grant([founding.operation], in: founding.libraryID, reason: action.reasonKey)
    }

    private func found() async {
        phase = .foundingStopped
        // The coordinator that founds is made only once the reader has ended.
        reader = nil
        sync.stopReading()
        await run(.founding) { [self] in
            // Somebody else may have given it up.
            guard try sync.vault.isInSyncLibrary() else { return end(.closed) }
            do {
                try await sync.resumeFounding { [self] founding in
                    if let grant = self.grant, grant.isLive { return grant }
                    let grant = try await self.authorize(.startSyncedLibrary, founding)
                    self.grant = grant
                    return grant
                }
            } catch let error as DeviceIdentityError {
                // What it covers was signed, or it covers nothing any more, so the next try asks anew.
                grant?.end()
                throw error
            }
            try Task.checkCancellation()
            phase = .restored
            letGo()
        }
    }

    // MARK: The management session

    /// The person types or clicks, and is there for the next ten minutes. Every step says so itself. False: the session, or
    /// this flow, is over.
    @discardableResult
    func noteActivity() -> Bool {
        guard isOpen else { return false }
        idleIntervals = 0
        if hold == nil { hold = SessionPolicy.holdIdleExpiry() }
        return renewSession()
    }

    private func renewSession() -> Bool {
        if devices?.managementSessionIsOpen() == true { return true }
        end(.managementSessionEnded)
        return false
    }

    /// After each `renewalInterval`. Once nobody seems to be there, the session ends as it does without this flow.
    func intervalPassed() {
        guard isOpen else { return }
        idleIntervals = isRunning ? 0 : idleIntervals + 1
        if idleIntervals < Self.idleLimit {
            _ = renewSession()
        } else {
            hold?.release()
            hold = nil
        }
    }

    private func keepSession() {
        guard let environment = devices?.environment, environment.automaticPolling else { return }
        Task { [weak self] in
            while true {
                try? await environment.sleep(Self.renewalInterval)
                guard let self, isOpen else { return }
                intervalPassed()
            }
        }
    }

    // MARK: The end

    /// Another account ends it. A gate that is closed says nothing yet.
    func accountMayHaveChanged() {
        if let accountName, sync.accountProblem(accountName) == .accountChanged { end(.accountChanged) }
    }

    func managementSessionEnded() { end(.managementSessionEnded) }

    private func end(_ reason: End) {
        let isReplacing = phase == .replacing
        switch phase {
        case .ended, .restored: return
        default: phase = .ended(reason)
        }
        failure = nil
        // A swap that runs is let go on, and there is no other flow before it has ended.
        if !isReplacing { stop() }
    }

    private func stop() {
        step?.cancel()
        if reader != nil { sync.stopReading() }
        letGo()
    }

    private func letGo() {
        grant?.end()
        (reader, asked, grant, key) = (nil, nil, nil, "")
        hold?.release()
        hold = nil
        if isOpen { devices?.syncRestore = nil }
    }

    private var isOpen: Bool { devices?.syncRestore === self }
}

private extension SyncRestoreFlow.Failure {
    init?(_ error: any Error) {
        if case DeviceIdentityError.authenticationCancelled = error { return nil }
        self = switch error {
        case let failure as Self: failure
        case let refusal as SyncEnrollmentRefusal: .refused(refusal)
        case SyncRestoreError.inLibrary: .refused(.inLibrary)
        case SyncRestoreError.nothingToRestore: .nothingToRestore
        case let unavailable as SyncUnavailable: .unavailable(unavailable.state)
        // Nobody has cancelled the step, so the gate has, or what runs has been stopped.
        case SyncTransportError.cancelled: .failed(.stalePermit)
        case let error as SyncTransportError: .failed(error)
        case let held as SyncHeldBack: .failed(held.reason)
        case SyncCoordinatorError.needsNewerVersion: .needsNewerVersion
        case DeviceIdentityError.authenticationFailed, VaultError.managementAuthenticationRequired: .notAuthenticated
        default: .other
        }
    }
}

extension DeviceCoordinator {
    /// Opens the one restore, or says why none begins. After a relaunch it starts with the founding that one has left.
    /// `renameSuffix` is the text behind the name of a credential whose own is taken, for the Mac that wrote it and a number
    /// from 1.
    func beginSyncRestore(renameSuffix: @escaping @Sendable (_ mac: String, _ number: Int) -> String) throws -> SyncRestoreFlow {
        guard managementSessionIsOpen() else { throw SyncEnrollmentRefusal.devices(.managementRequired) }
        guard let sync else { throw SyncEnrollmentRefusal.devices(.storageUnavailable) }
        guard syncPairing == nil, syncRestore == nil else { throw SyncEnrollmentRefusal.enrollmentOpen }
        let (phase, accountName): (SyncRestoreFlow.Phase, String?) = try SyncEnrollmentRefusal.reading {
            guard let binding = try vault.requireReadableSyncBinding(), !binding.hasEnded else { return (.key, nil) }
            if binding.isMember { throw SyncEnrollmentRefusal.inLibrary }
            // It is settled later, because that takes CloudKit.
            if try vault.unfinishedSyncJoin()?.consentEnds != nil { return (.key, nil) }
            // A founding for the first Add goes on with that one.
            guard try binding.founder != nil && vault.syncEnrollment() == nil else { throw SyncEnrollmentRefusal.unfinished }
            return (.foundingStopped, binding.userRecordName)
        }
        let flow = SyncRestoreFlow(self, sync: sync, at: phase, accountName: accountName, renameSuffix: renameSuffix)
        syncRestore = flow
        return flow
    }
}
