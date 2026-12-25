import AskKeyDevices
import AskKeyVault
import Foundation

/// Why the library was not deleted, or no new one was founded.
enum SyncLibraryObstacle: Error, Equatable, Sendable {
    /// Sync does not run here now (`SyncServices.state`).
    case unavailable(SyncServicesState)
    /// The library is still in iCloud, as far as this Mac knows, so there is nothing to start over from.
    case notGone
    /// What CloudKit or the network last answered, or `other`.
    case failed(SyncTransportError)

    init(_ error: any Error) {
        self = switch error {
        case let obstacle as Self: obstacle
        case let unavailable as SyncUnavailable: .unavailable(unavailable.state)
        case let error as SyncTransportError: .failed(error)
        default: .failed(.other)
        }
    }
}

enum SyncLibraryDeletionState: Equatable, Sendable {
    case idle
    case running
    /// It is gone from iCloud, and this Mac is in no library.
    case deleted
    /// As far as this Mac knows the library is still there, and nothing here has ended. The person can try again.
    case failed(SyncLibraryObstacle)
}

/// *Delete Synced Library from iCloud* (credential-sync spec → Removal, leaving, erase and reset): it ends sync on every Mac,
/// and each keeps its credentials. Nothing is signed, and nothing else has to work for it: it goes in a freeze, at an open
/// fork and with a full iCloud too. The other Macs find the library gone.
@Observable
@MainActor
final class SyncLibraryDeletion {
    private(set) var state = SyncLibraryDeletionState.idle

    @ObservationIgnored private let sync: SyncServices
    @ObservationIgnored private let environment: DeviceCoordinatorEnvironment
    /// From the prompt on.
    @ObservationIgnored private var isDeleting = false

    init(_ sync: SyncServices, _ environment: DeviceCoordinatorEnvironment) { (self.sync, self.environment) = (sync, environment) }

    /// The person has confirmed, apart from the system authentication, that every Mac's sync ends. Returns once it is over, and
    /// `state` says how. Throws a `SyncLibraryObstacle` before it asks, and otherwise why they are not authenticated.
    func delete() async throws {
        guard !isDeleting else { return }
        guard case .running = sync.state, let binding = sync.running?.binding else { throw SyncLibraryObstacle.unavailable(sync.state) }
        isDeleting = true
        defer { isDeleting = false }
        let session = try await SyncSignatureAuthorization(vault: sync.vault, authenticate: environment.authenticate)
            .consent(reason: ManagementAuthenticationAction.deleteSyncedLibrary.reasonKey)
        state = .running
        let hold = SessionPolicy.holdIdleExpiry()
        defer { hold.release() }
        do {
            try await sync.withCoordinator { coordinator in
                // It is another library if this Mac has left the one that the person meant.
                guard sync.running?.binding == binding else { throw SyncUnavailable(state: sync.state) }
                try await coordinator.deleteOwnLibrary(session: session)
                try await Self.end(binding, in: sync.vault)
            }
            state = .deleted
        } catch VaultError.managementAuthenticationRequired {
            // The window was closed before it began.
            state = .idle
        } catch { state = .failed(SyncLibraryObstacle(error)) }
    }

    /// The person has read how it ended.
    func dismiss() { if state != .running { state = .idle } }

    /// Off the main actor, because a pass of the coordinator that runs may hold the database.
    private nonisolated static func end(_ binding: Data, in vault: Vault) async throws { try vault.endDeletedSyncLibrary(binding) }
}

private extension SyncCoordinator {
    /// Deletes this Mac's own library, if the management session is still the one in which the person has authenticated. It
    /// waits for no upload. The binding is the caller's to end.
    func deleteOwnLibrary(session: UInt64) async throws {
        makeRoom(for: .statement, readsItself: true)
        try await serialized { (turn: borrowing Turn) in
            guard self.vault.managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
            try await self.deleteLibrary(self.libraryID, turn)
        }
    }
}
