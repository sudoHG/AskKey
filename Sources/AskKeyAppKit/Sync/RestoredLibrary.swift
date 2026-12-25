import AskKeyDevices
import AskKeyVault
import Foundation

extension SyncTransport {
    /// Deletes a library from iCloud, with everything in it. If no answer came, the libraries that are there say whether it has
    /// gone.
    func deleteLibrary(_ library: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        do { try await deleteZone(library, permit: permit) } catch {
            guard [.networkUnavailable, .timedOut].contains(error), let left = try? await libraryZones(permit: permit.accountPermit),
                  !left.contains(library) else { throw error }
        }
    }
}

/// The library that a restore has brought here stays in iCloud (credential-sync spec → Recovery key, rotation and restore).
/// `SyncStatus.restoredLibrary` offers to delete it once iCloud has a complete copy without it.
extension SyncCoordinator {
    /// Everything here has been sent, and the new recovery key is saved, or the person has declined one.
    func restoredLibrary(_ sends: SyncOutboundStatus) throws -> SyncRestoredLibrary? {
        guard let binding = try vault.syncBinding(), let library = binding.restored, binding.offersRecoveryKey != true,
              sends.waiting.isEmpty, sends.unreadableCount == 0, let pass, pass.update.ended == nil else { return nil }
        guard pass.chain.state.recoveryKey != nil else { return library }
        return try recoveryKey.map { $0.isInCloud && !$0.isUnsaved } == true ? library : nil
    }

    /// Deletes it, while it is offered. This Mac's own library stays as it is.
    func deleteRestoredLibrary(_ library: SyncID) async throws {
        try await serialized { (turn: borrowing Turn) in
            guard try self.restoredLibrary(self.vault.syncOutboundStatus(writer: self.counters.device))?.libraryID == library else {
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            try await self.deleteLibrary(library, turn)
        }
    }
}

extension SyncServices {
    /// The person keeps it, and is not asked again.
    func keepRestoredLibrary(_ library: SyncID) throws {
        try vault.endSyncRestoredLibraryOffer(library)
        readStatusAgain()
    }

    /// The person has confirmed that the Macs which are still in it lose their sync, and authenticates. If this throws, it is
    /// offered again.
    func deleteRestoredLibrary(_ library: SyncID, authenticate: @escaping @MainActor (String, [String]) async -> ManagementAuthenticationResult)
        async throws {
        try await SyncSignatureAuthorization(vault: vault, authenticate: authenticate)
            .consent(reason: ManagementAuthenticationAction.deleteSyncedLibrary.reasonKey)
        try await withCoordinator { try await $0.deleteRestoredLibrary(library) }
        try keepRestoredLibrary(library)
    }
}
