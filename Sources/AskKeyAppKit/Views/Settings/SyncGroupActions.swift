import AskKeyDevices
import AskKeyVault

/// What the sync group does without a sheet. What fails is said as everywhere in the window.
extension VaultViewModel {
    /// **Ignore…**, for the records that did not open.
    func ignoreSyncSetAsideRecords() async {
        renewBackupActivity()
        guard let authenticator = await confirmDeviceOwner(reason: SyncSetAsideCopy.ignoreReason) else { return }
        let ignore = credentialMutations.syncDecisions.ignoreSetAside
        await write { try ignore(authenticator) }
    }

    /// **Mark as Revoked** for what the Mac of this admission could read.
    func markSyncEntriesRevoked(_ admission: SyncDigest, _ entries: [SyncExposureEntry]) async {
        await syncDecisions.markRevoked {
            renewBackupActivity()
            let mark = credentialMutations.syncDecisions.markRevoked
            await write { try mark(admission, entries) }
        }
    }

    /// Off the main thread, because a pass of sync may hold the database.
    private func write(_ body: @escaping () throws -> Void) async {
        let generation = managementAuthorizationGeneration
        let result = await Task.detached(priority: .userInitiated) { Result { try body() } }.value
        guard case .failure(let error) = result, generation == managementAuthorizationGeneration else { return }
        presentError(error)
    }
}
