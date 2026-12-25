import AskKeyDevices
import AskKeyVault
import Observation
import SwiftUI

/// The choice at a fork of the library that this Mac is in or joins (credential-sync spec → Freeze and branch choice).
@MainActor
@Observable
final class SyncChooserModel {
    /// The branches of the first open fork.
    struct Fork: Equatable {
        var branches: [SyncForkBranch] = []
        var ownAdmission: SyncDigest?
    }

    struct Calls {
        /// Nil while nobody knows the branches yet, and without any once nothing is left to choose.
        var read: @MainActor () async throws -> Fork?
        var choose: @MainActor (SyncForkBranch, ManagementAuthenticator) async throws -> Void
        /// Whether the App's management session is open, keeping the Vault's open too.
        var keepSession: @MainActor () -> Bool

        static let none = Calls(read: { Fork() }, choose: { _, _ in throw SyncCoordinatorError.changeNoLongerApplies },
                                keepSession: { false })
    }

    /// The open sheet.
    private(set) var sheet: SyncChooserSheet.Content?
    /// A choice waits, for the system authentication or for its turn. It goes on without the sheet.
    private(set) var isChoosing = false

    private let calls: Calls
    private let authenticate: (String) async -> ManagementAuthenticationResult
    private let interval: Duration

    /// Goes up when the sheet opens or closes. What was started for an earlier one is dropped.
    @ObservationIgnored private var visit = 0
    /// Those that the sheet shows, as the coordinator wants them back.
    @ObservationIgnored private var branches: [SyncForkBranch] = []
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherRead = false

    init(calls: Calls, interval: Duration = .seconds(30), authenticate: @escaping (String) async -> ManagementAuthenticationResult) {
        (self.calls, self.interval, self.authenticate) = (calls, interval, authenticate)
    }

    func open() {
        guard sheet == nil, calls.keepSession() else { return }
        visit += 1
        (sheet, branches) = (.init(), [])
        refresh()
    }

    /// Takes nothing back: a choice that waits goes on.
    func close() {
        guard sheet != nil else { return }
        visit += 1
        sheet = nil
    }

    /// The state of sync has changed, and with it maybe the branches. One read runs at a time.
    func refresh() {
        guard sheet != nil else { return }
        needsAnotherRead = true
        guard reading == nil else { return }
        reading = Task {
            while needsAnotherRead {
                needsAnotherRead = false
                let asked = visit
                let result: Result<Fork?, any Error>
                do { result = .success(try await calls.read()) } catch { result = .failure(error) }
                if asked == visit { show(result) }
            }
            reading = nil
        }
    }

    private func show(_ result: Result<Fork?, any Error>) {
        branches = []
        switch result {
        case .success(nil):
            sheet?.lists = .waiting
        case .success(let fork?) where fork.branches.isEmpty:
            // Decided, here or on another Mac.
            close()
        case .success(let fork?):
            branches = fork.branches
            sheet?.lists = .known(fork.branches.map { SyncListChoice($0, ownAdmission: fork.ownAdmission) })
        case .failure(let error):
            // What was shown may not be true any more, so nothing of it can be chosen.
            sheet?.lists = .failed(SyncConflictViewModel.feedback(error))
        }
    }

    func choose(_ list: SyncDigest) {
        guard sheet != nil, !isChoosing, let branch = branches.first(where: { $0.child == list }) else { return }
        isChoosing = true
        sheet?.feedback = nil
        let visit = visit
        // A fetch that runs comes first, for up to ten minutes: longer than the session waits for a person.
        let hold = SessionPolicy.holdIdleExpiry()
        let renewal = Task {
            while !Task.isCancelled, calls.keepSession() { try? await Task.sleep(for: interval) }
        }
        Task {
            let feedback = await chosen(branch)
            renewal.cancel()
            hold.release()
            isChoosing = false
            // A sheet that was opened meanwhile reads for itself.
            if visit == self.visit { sheet?.feedback = feedback }
            refresh()
        }
    }

    private func chosen(_ branch: SyncForkBranch) async -> DevicesPresentation.Notice? {
        let result = await authenticate(SyncChoiceCopy.reason)
        guard case .authenticated(let authenticator) = result else { return SyncConflictViewModel.feedback(result) }
        do {
            try await calls.choose(branch, authenticator)
            return nil
        } catch SyncCoordinatorError.changeNoLongerApplies {
            return .init(text: appLocalized("Something changed. Review it again."), isWarning: false)
        } catch {
            return SyncConflictViewModel.feedback(error)
        }
    }
}

extension SyncListChoice {
    init(_ branch: SyncForkBranch, ownAdmission: SyncDigest?) {
        let known = branch.signers + branch.members
        var changers: [SyncDigest] = []
        for change in branch.recoveryKeyChanges where !changers.contains(change.signer) { changers.append(change.signer) }
        self.init(id: branch.child,
                  // In the order of the sync group.
                  members: branch.members.sorted { $0.position < $1.position }.map { .init(name: $0.member.displayName, isThisMac: $0.digest == ownAdmission) },
                  signers: branch.signers.map(\.member.displayName),
                  recoveryKeyChangers: changers.map { changer in
                      SyncDecisionText.mac(known.first { $0.digest == changer }?.member.displayName)
                  })
    }
}

extension SyncChooserModel.Calls {
    static let live = asking({ DeviceServicesHost.coordinator?.sync }, join: { DeviceServicesHost.coordinator?.syncJoin },
                             keepSession: { DeviceServicesHost.coordinator?.managementSessionIsOpen() ?? false })

    static func asking(_ sync: @escaping @MainActor () -> SyncServices?, join: @escaping @MainActor () -> SyncEnrollmentJoin?,
                       keepSession: @escaping @MainActor () -> Bool) -> Self {
        Self(read: {
            guard let sync = sync() else { return nil }
            do {
                return try await sync.withCoordinator { coordinator in
                    // Until the first fetch since launch nobody knows the chain.
                    guard let admission = await coordinator.pass?.update.admission else { return nil }
                    return .init(branches: try await coordinator.openForks.first?.branches ?? [], ownAdmission: admission)
                }
            } catch let refusal as SyncUnavailable {
                // The chosen list does not have this Mac, or a join that was taken back has left.
                if case .ended = refusal.state { return .init() }
                throw refusal
            }
        }, choose: { branch, authenticator in
            // A join reads the library anew after a choice, or goes on to leave it.
            if let join = join(), let state = join.state, SyncJoinStep(state) != nil {
                return try await join.choose(branch, using: authenticator)
            }
            guard let sync = sync() else { throw SyncCoordinatorError.changeNoLongerApplies }
            try await sync.withCoordinator { try await $0.choose(branch, using: authenticator) }
        }, keepSession: keepSession)
    }
}
