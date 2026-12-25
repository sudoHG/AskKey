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
        /// It stays or is cleared, as the person chooses.
        case stays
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

    /// By what this Mac knows, without asking CloudKit, so that it also works without a connection.
    func review(_ target: SyncDigest) async throws -> SyncRemovalReview {
        guard case .running = sync.state, let pass = await sync.running?.coordinator.pass else {
            throw SyncRemovalObstacle.unavailable(sync.state)
        }
        if pass.chain.hasOpenFork { throw SyncRemovalObstacle.forkOpen }
        if pass.needsNewerVersion { throw SyncRemovalObstacle.needsNewerVersion }
        let state = pass.chain.state, own = pass.update.admission
        guard target != own, let mac = state.admission(target), mac.isCurrent else { throw SyncRemovalObstacle.notMember }
        let recoveryKey: SyncRemovalReview.RecoveryKey = switch state.recoveryKey?.setter {
        case nil: .notSet
        case target?: .goes
        default: .stays
        }
        return SyncRemovalReview(
            target: .init(mac), added: state.members.filter { $0.addedBy == target && $0.digest != own }.map(SyncRemovalReview.Mac.init),
            recoveryKey: recoveryKey, lastMember: pass.lastMember(after: target))
    }

    /// The person has confirmed. Returns once the system has authenticated them, and `states` says the rest.
    func remove(_ target: SyncDigest, exposure: SyncStatement.Exposure, clearsRecoveryKey: Bool = false) async throws {
        guard states[target] != .running else { return }
        _ = try await review(target)
        try await SyncSignatureAuthorization(vault: sync.vault, authenticate: environment.authenticate)
            .consent(reason: ManagementAuthenticationAction.removeSyncMac.reasonKey)
        // Two sheets may have asked.
        guard states[target] != .running else { return }
        run(SyncRemovalOrder(target: target, exposure: exposure, recoveryKey: clearsRecoveryKey ? .clear : .keep))
    }

    /// The person has read why it failed.
    func dismiss(_ target: SyncDigest) {
        if case .failed = states[target] { states[target] = nil }
    }

    /// `isAgain`: it was interrupted, so its statement may be stored, and it goes on also when sync does not run now.
    private func run(_ order: SyncRemovalOrder, isAgain: Bool = false) {
        states[order.target] = .running
        Task {
            do {
                try await sync.withCoordinator { try await $0.remove(order) }
                states[order.target] = nil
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
        if let order = try? await coordinator.interruptedRemoval(), states[order.target] == nil { states[order.target] = .running }
        if let failed = await coordinator.takeFailedRemoval() { states[failed.target] = .failed(SyncRemovalObstacle(failed.error)) }
        if let pass = await coordinator.pass {
            for target in states.keys where !pass.chain.state.isMember(target) { states[target] = nil }
        }
        interrupted.removeAll { states[$0.target] != .running }
        guard status?.hasFetched == true else { return }
        let orders = interrupted
        interrupted = []
        for order in orders { run(order, isAgain: true) }
    }
}

private extension SyncRemovalReview.Mac {
    init(_ admission: SyncAdmission) { self.init(admission: admission.digest, name: admission.member.displayName) }
}
