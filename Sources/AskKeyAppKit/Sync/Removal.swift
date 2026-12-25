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
    /// It was to replace the recovery key, and the App quit before that was done. The new key is lost.
    case interrupted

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

    init(_ failure: SyncRemovalOrder.Failure) {
        self = switch failure {
        case .forkOpen: .forkOpen
        case .needsNewerVersion: .needsNewerVersion
        case .transport(let error): .failed(error)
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
/// in the management session and with one system authentication. That is kept as an order (`SyncRemovalOrder`), which runs
/// without its sheet, also after a quit, until the Mac is off the list or has not been removed for a reason that `states` says.
@Observable
@MainActor
final class SyncRemoval {
    /// By admission.
    private(set) var states: [SyncDigest: SyncRemovalState] = [:]

    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    /// The one whose flow replaces the recovery key now, and says itself how it goes.
    @ObservationIgnored private var replacing: SyncDigest?

    init(_ sync: SyncServices, _ environment: DeviceCoordinatorEnvironment) {
        (self.sync, self.environment) = (sync, environment)
        // A fetch may have gone on with one, or another Mac may have removed it.
        sync.onNews.append { [weak self] in self?.read() }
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

    /// The person has confirmed. Returns once the system has authenticated them and that is kept, and `states` says the rest.
    /// `key`: they chose to clear the one that they saw (`SyncRemovalReview.RecoveryKey.stays`).
    func remove(_ target: SyncDigest, exposure: SyncStatement.Exposure, clearing key: SyncDigest? = nil) async throws {
        guard states[target] != .running else { return }
        let binding = sync.running?.binding
        _ = try await review(target)
        try await SyncSignatureAuthorization(vault: sync.vault, authenticate: environment.authenticate)
            .consent(reason: ManagementAuthenticationAction.removeSyncMac.reasonKey)
        // Two sheets may have asked.
        guard let binding, states[target] != .running else { return }
        do {
            try sync.vault.orderSyncRemoval(SyncRemovalOrder(target: target, exposure: exposure, clears: key), binding: binding)
        } catch { throw SyncRemovalObstacle(error) }
        run(target)
    }

    /// The person chose to replace the key that they saw. `DeviceCoordinator.syncRecoveryKeys` carries it out, with one
    /// authentication for both, and it ends with that flow: a quit loses the new key, so nothing goes on with it, and `states`
    /// says so. If the key can no longer be replaced once they have consented, the Mac is removed without the new one, as
    /// `states` then says.
    func replacing(_ key: SyncDigest, removing target: SyncDigest, exposure: SyncStatement.Exposure) -> SyncRecoveryKeyChange {
        .replace(key, removing: target, exposure: exposure, in: sync.vault, onConsent: { [weak self] binding in
            guard let self else { return }
            try sync.vault.orderSyncRemoval(SyncRemovalOrder(target: target, exposure: exposure, phase: .replacingKey), binding: binding)
            replacing = target
        }, onEnd: { [weak self] noLongerApplies in
            guard let self else { return }
            replacing = nil
            change { orders in
                guard let index = orders.firstIndex(where: { $0.target == target && $0.phase == .replacingKey }) else { return }
                guard noLongerApplies else {
                    orders.remove(at: index)
                    return
                }
                (orders[index].phase, orders[index].hasLostNewKey) = (.running, true)
            }
            if noLongerApplies { run(target) }
        })
    }

    /// The person has read why it failed, or what became of the recovery key.
    func dismiss(_ target: SyncDigest) {
        change { $0.removeAll { $0.target == target && $0.phase != .running } }
    }

    private func change(_ change: (inout [SyncRemovalOrder]) -> Void) {
        if let binding = try? sync.vault.syncBinding()?.id { try? sync.vault.changeSyncRemovals(binding: binding, change) }
        read()
    }

    private func run(_ target: SyncDigest) {
        read()
        Task {
            // Its order says how it ended. Where there is no coordinator now, the next complete fetch goes on with it.
            try? await sync.withCoordinator { try await $0.remove(target) }
            // It may be the first to find that the library is gone, or that iCloud is full.
            sync.readStatusAgain()
            read()
        }
    }

    /// What is not dismissed yet, as the orders say it. Without a library there are none.
    private func read() {
        guard let orders = try? sync.vault.syncRemovalOrders() else { return }
        let read = Dictionary(uniqueKeysWithValues: orders.compactMap { order -> (SyncDigest, SyncRemovalState)? in
            switch order.phase {
            case .running: (order.target, .running)
            case .replacingKey: order.target == replacing ? nil : (order.target, .failed(.interrupted))
            case .failed(let failure): (order.target, .failed(.init(failure)))
            case .removedWithoutNewKey(let isKeySet): (order.target, .removedWithoutNewKey(isKeySet: isKeySet))
            }
        })
        if read != states { states = read }
    }
}

private extension SyncRemovalReview.Mac {
    init(_ admission: SyncAdmission) { self.init(admission: admission.digest, name: admission.member.displayName) }
}
