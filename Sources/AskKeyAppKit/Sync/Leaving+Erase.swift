import AskKeyDevices
import AskKeyVault
import Foundation

/// The Leave that a local erase tries (credential-sync spec → Removal, leaving, erase and reset), between the owner's
/// confirmation and the erase's first step. That confirmation covers it. It tells the other Macs that this one is gone, and
/// the erase goes on whatever became of it.
extension DeviceCoordinator {
    /// For the final head and the Leave together.
    static let farewellLimit: TimeInterval = 10

    /// Returns at once on a Mac that has nothing to leave or cannot say so, and otherwise after `farewellLimit` at the latest,
    /// also if a call does not return.
    func leaveBeforeErase(_ confirmed: LocalVaultEraseConfirmation) async {
        guard let sync, let clock = environment.backend?.clock, sync.mayLeaveBeforeErase,
              let library = (try? vault.syncBinding()).flatMap({ SyncID(rawValue: $0.libraryID) }) else { return }
        let end = clock.now().addingTimeInterval(Self.farewellLimit)
        let grant = SyncSignatureAuthorization.eraseGrant(confirmed, in: library, until: end, clock: clock)
        let (isOver, over) = AsyncStream.makeStream(of: Void.self)
        let leave = Task {
            try? await sync.withCoordinator { try await $0.leaveForErase(approvedBy: grant) }
            over.finish()
        }
        let limit = Task {
            try? await clock.sleep(until: end)
            over.finish()
        }
        for await _ in isOver {}
        // From here on nothing hands the Leave over any more. One that is on its way may still get through.
        grant.end()
        leave.cancel()
        limit.cancel()
    }
}

private extension SyncServices {
    /// A member whose sync runs and could go on, or a joining Mac that is on the list.
    var mayLeaveBeforeErase: Bool {
        switch state {
        case .running(let status?): status.freeze == nil && SyncLeaving.cause(status) == nil
        case .running(nil): (try? vault.syncBinding()).map { $0.freeze == nil } == true
        default: (try? vault.unfinishedSyncJoin())?.isAdded == true
        }
    }
}

private extension SyncCoordinator {
    func leaveForErase(approvedBy grant: SyncSignatureGrant) async throws {
        // What CloudKit does not have goes with the erase, whatever the person knows of it.
        if try vault.syncBinding()?.isMember == true { return try await leaveSync(.localErase, approvedBy: grant, withoutUnsent: true) }
        // A Mac that never was a member has written no head.
        try await append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.localErase, finalHead: nil)) }
    }
}
