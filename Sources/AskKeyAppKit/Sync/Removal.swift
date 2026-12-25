import AskKeyDevices
import AskKeyVault
import Foundation

/// Why a Mac is not removed now, or was not.
enum SyncRemovalObstacle: Error, Equatable, Sendable {
    /// The person has to choose a branch first.
    case forkOpen
    /// Another member runs a newer version of the App.
    case needsNewerVersion
    /// It is no other member of the library any more.
    case notMember
    /// Sync does not run here now (`SyncServices.state`).
    case unavailable(SyncServicesState)
    /// The library could not be read, or the statement not sent.
    case failed(SyncTransportError)

    init(_ error: any Error) {
        self = switch error {
        case let obstacle as Self: obstacle
        case let unavailable as SyncUnavailable: .unavailable(unavailable.state)
        case SyncCoordinatorError.forkOpen: .forkOpen
        case SyncCoordinatorError.needsNewerVersion: .needsNewerVersion
        case let error as SyncTransportError: .failed(error)
        default: .failed(.other)
        }
    }
}

enum SyncRemovalState: Equatable, Sendable {
    case running
    /// Nothing sends it any more, and another try is a new one.
    case failed(SyncRemovalObstacle)
    /// It is removed, but without the new recovery key that was to come with it, which counts for nothing. The key that was
    /// set stays, or another one that came since; or none is set any more.
    case removedWithoutNewKey(isKeySet: Bool)
}

/// What the person is told before a Remove is confirmed (credential-sync spec → Removal, leaving, erase and reset).
struct SyncRemovalReview: Equatable, Sendable {
    struct Mac: Equatable, Sendable {
        let admission: SyncDigest
        let name: String
    }

    enum RecoveryKey: Equatable, Sendable {
        case notSet
        /// The target set it, so it is cleared.
        case goes
        /// It was set by this statement, and stays, is cleared or is replaced, as the person chooses.
        case stays(SyncDigest)
    }

    let target: Mac
    /// The members that the target added, without this Mac. Whoever controls the target may control them too.
    let added: [Mac]
    let recoveryKey: RecoveryKey
    /// What the choice Keep leaves to the only member, if one alone stays. After Clear that one has no key.
    let lastMember: SyncLastMember?
}

/// Removing another Mac from this one (credential-sync spec → Removal, leaving, erase and reset). The person confirms once,
/// in the management session and with one system authentication, and then it runs without its sheet, until the Mac is off the
/// list or has not been removed for a reason that `states` keeps. What a quit interrupts, the first complete fetch of the next
/// launch goes on with (`SyncCoordinator.resumeRemoval`).
@Observable
@MainActor
final class SyncRemoval {
    /// By admission.
    private(set) var states: [SyncDigest: SyncRemovalState] = [:]

    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    /// Those that a closed gate interrupted, until the coordinator that follows has fetched.
    @ObservationIgnored private var interrupted: [SyncRemovalOrder] = []

    init(_ sync: SyncServices, _ environment: DeviceCoordinatorEnvironment) {
        (self.sync, self.environment) = (sync, environment)
        sync.onNews.append { [weak self] in await self?.review() }
    }

    /// By what this Mac knows, without asking CloudKit, so that it also works without a connection, and before the first fetch
    /// after a launch has ended.
    func review(_ target: SyncDigest) async throws -> SyncRemovalReview {
        guard case .running = sync.state, let coordinator = sync.running?.coordinator else {
            throw SyncRemovalObstacle.unavailable(sync.state)
        }
        let known: SyncChainPass?
        do { known = try await coordinator.known } catch { throw SyncRemovalObstacle(error) }
        guard let pass = known else { throw SyncRemovalObstacle.unavailable(sync.state) }
        let mac = try pass.removable(target), state = pass.chain.state, own = pass.update.admission
        let recoveryKey: SyncRemovalReview.RecoveryKey = switch state.recoveryKey {
        case nil: .notSet
        case let key? where key.setter == target: .goes
        case let key?: .stays(key.statement)
        }
        return SyncRemovalReview(
            target: .init(mac), added: state.members.filter { $0.addedBy == target && $0.digest != own }.map(SyncRemovalReview.Mac.init),
            recoveryKey: recoveryKey, lastMember: pass.lastMember(after: target))
    }

    /// The person has confirmed. Returns once the system has authenticated them, and `states` says the rest. `key`: they chose
    /// to clear the one that they saw (`SyncRemovalReview.RecoveryKey.stays`).
    func remove(_ target: SyncDigest, exposure: SyncStatement.Exposure, clearing key: SyncDigest? = nil) async throws {
        guard states[target] != .running else { return }
        _ = try await review(target)
        try await SyncSignatureAuthorization(vault: sync.vault, authenticate: environment.authenticate)
            .consent(reason: ManagementAuthenticationAction.removeSyncMac.reasonKey)
        // Two sheets may have asked.
        guard states[target] != .running else { return }
        run(SyncRemovalOrder(target: target, exposure: exposure, recoveryKey: key.map { .clear($0) } ?? .keep))
    }

    /// The person chose to replace the key that they saw. `DeviceCoordinator.syncRecoveryKeys` carries it out, with one
    /// authentication for both, and it ends with that flow. If the key can no longer be replaced once they have consented, the Mac is removed
    /// without the new one, as `states` then says.
    func replacing(_ key: SyncDigest, removing target: SyncDigest, exposure: SyncStatement.Exposure) -> SyncRecoveryKeyChange {
        .replace(key, removing: target, exposure: exposure, in: sync.vault) { [weak self] in
            guard let self, states[target] != .running else { return }
            run(SyncRemovalOrder(target: target, exposure: exposure, hasLostNewKey: true))
        }
    }

    /// The person has read why it failed, or what became of the recovery key.
    func dismiss(_ target: SyncDigest) {
        if states[target] != .running { states[target] = nil }
    }

    /// `isAgain`: it was interrupted, so its statement may be stored, and it goes on also when sync does not run now.
    private func run(_ order: SyncRemovalOrder, isAgain: Bool = false) {
        states[order.target] = .running
        Task {
            do {
                let isKeySet = try await sync.withCoordinator {
                    try await $0.remove(order)
                    return await $0.pass?.chain.state.recoveryKey != nil
                }
                states[order.target] = order.hasLostNewKey ? .removedWithoutNewKey(isKeySet: isKeySet) : nil
            } catch where error is SyncRemovalInterrupted || isAgain && error is SyncUnavailable {
                interrupted.append(order)
            } catch {
                states[order.target] = .failed(SyncRemovalObstacle(error))
            }
        }
    }

    /// Something may have changed: another call, or another Mac, may have removed one of them, or a fetch may have gone on
    /// with one of the last launch.
    private func review() async {
        guard case .running(let status) = sync.state, let coordinator = sync.running?.coordinator else {
            // No library, no list. Any other state may be over soon.
            switch sync.state {
            case .noLibrary, .ended, .unfinished: (states, interrupted) = ([:], [])
            default: break
            }
            return
        }
        let stored = try? await coordinator.interruptedRemoval()?.target, pass = await coordinator.pass
        let failed = await coordinator.takeFailedRemoval(), isCurrent = sync.running?.coordinator === coordinator
        if isCurrent, let stored, states[stored] == nil { states[stored] = .running }
        // Nobody says it again, so it counts for what is listed even if another coordinator runs by now.
        if let failed, isCurrent || states[failed.target] == .running {
            states[failed.target] = .failed(SyncRemovalObstacle(failed.error))
        }
        // The one that runs has news of its own.
        guard isCurrent else { return }
        if let pass {
            for (target, state) in states where !pass.chain.state.isMember(target) {
                if case .removedWithoutNewKey = state { continue }
                // It ends by itself, and may have something to say.
                if interrupted.contains(where: { $0.target == target && $0.hasLostNewKey }) { continue }
                states[target] = nil
            }
        }
        interrupted.removeAll { states[$0.target] != .running }
        guard status?.hasFetched == true else { return }
        // With what is stored, each complete read goes on.
        let orders = interrupted.filter { $0.target != stored }
        interrupted.removeAll { orders.contains($0) }
        for order in orders { run(order, isAgain: true) }
    }
}

private extension SyncRemovalReview.Mac {
    init(_ admission: SyncAdmission) { self.init(admission: admission.digest, name: admission.member.displayName) }
}
