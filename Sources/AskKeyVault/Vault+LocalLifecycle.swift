import CryptoKit
import Foundation

extension Vault {
    /// Checks first what can refuse the erase: the management session, the
    /// system authentication and the typed word. Then this Mac says goodbye to
    /// the library it syncs with (`setLocalEraseFarewell`), which takes a
    /// bounded time, and from there on the erase goes on whatever happens.
    @MainActor
    public func eraseLocalLibrary(
        confirmation: String,
        language: LocalVaultEraseLanguage,
        using authenticator: ManagementAuthenticator
    ) async throws {
        try requireManagementSession()
        let coordinator = makeLocalEraseCoordinator()
        let confirmed = try coordinator.confirm(confirmation, language: language, using: authenticator)
        await deviceState.eraseFarewell?(confirmed)
        try coordinator.erase(confirmed)
    }

    /// Completes an erase the App sealed. Any other journal stops Agent
    /// access in this process and throws `LocalVaultEraseError.unverifiedJournal`
    /// without deleting anything; the owner then erases again or discards it.
    public func recoverInterruptedLocalErase() throws {
        do {
            try makeLocalEraseCoordinator().recoverIfNeeded()
        } catch LocalVaultEraseError.unverifiedJournal {
            if (try? agentAccessGate.beginExclusiveChange()) != nil {
                quiesceAgentAccess()
                agentAccessGate.endExclusiveChange(paused: true)
            }
            throw LocalVaultEraseError.unverifiedJournal
        }
    }

    /// Erases after the owner confirmed an unverified journal's erase with
    /// system authentication and the typed confirmation, as Settings' erase
    /// needs. Management stays locked while a journal exists, so this does
    /// not need a management session.
    public func confirmUnverifiedLocalErase(
        confirmation: String,
        language: LocalVaultEraseLanguage,
        using authenticator: ManagementAuthenticator
    ) throws {
        try makeLocalEraseCoordinator().confirmUnverifiedErase(
            confirmation: confirmation, language: language, using: authenticator
        )
    }

    /// Continues, after system authentication, an erase the owner already
    /// confirmed that stopped partway; only a sealed journal is continued.
    public func retryUnfinishedLocalErase(using authenticator: ManagementAuthenticator) throws {
        try makeLocalEraseCoordinator().retryUnfinishedErase(using: authenticator)
    }

    /// Removes an unverified journal and leaves the library and its keys as
    /// they are. Throws `LocalVaultEraseError.eraseUnfinished` instead when
    /// an erase the owner confirmed has begun.
    public func discardUnverifiedLocalErase() throws {
        try makeLocalEraseCoordinator().discardUnverifiedJournal()
    }

    /// Whether an erase the owner confirmed has begun and not finished.
    public func hasUnfinishedLocalErase() -> Bool {
        makeLocalEraseCoordinator().hasSealedJournal()
    }

    func makeLocalEraseCoordinator(
        journal: LocalVaultEraseJournalStore? = nil,
        deleteEncryptedData: (@Sendable () throws -> Void)? = nil,
        deleteLocalKey: (@Sendable () throws -> Void)? = nil
    ) -> LocalVaultEraseCoordinator {
        LocalVaultEraseCoordinator(
            journal: journal ?? FileLocalVaultEraseJournalStore(
                url: localEraseJournalURL
            ),
            actions: .init(
                quiesceOperations: { [weak self] in
                    guard let self else { throw VaultError.databaseError("Vault lifecycle unavailable.") }
                    try self.quiesceForLocalErase()
                },
                cleanupDeliveries: { [weak self] in
                    guard let self else { throw VaultError.databaseError("Vault lifecycle unavailable.") }
                    self.cleanupRuntimeFileDeliveries()
                    guard !self.hasRuntimeFileCleanupFailures else {
                        throw VaultError.databaseError(
                            "Temporary credential cleanup must finish before local erase."
                        )
                    }
                },
                deleteEncryptedData: deleteEncryptedData ?? { [weak self] in
                    guard let self else { throw VaultError.databaseError("Vault lifecycle unavailable.") }
                    try self.deleteEncryptedLocalData()
                },
                deleteLocalKey: deleteLocalKey ?? { [weak self] in
                    guard let self else { throw VaultError.databaseError("Vault lifecycle unavailable.") }
                    try self.deleteAllLocalKeyMaterial()
                }
            ),
            appKey: { [weak self] in
                guard let self else { throw VaultError.databaseError("Vault lifecycle unavailable.") }
                return try self.localEraseJournalKey()
            }
        )
    }

    /// The App key as stored, which seals and verifies the erase journal.
    /// Nil only when the key is confirmed missing; a failed read throws.
    private func localEraseJournalKey() throws -> SymmetricKey? {
        do {
            return SymmetricKey(data: try appKeyStore().loadAppKey())
        } catch AppKeyStoreError.missingAppKey {
            return nil
        }
    }

    private func quiesceForLocalErase() throws {
        stopDeviceServicesForLocalErase()
        _ = try agentAccessGate.beginExclusiveChange()
        quiesceAgentAccess()
        agentAccessGate.endExclusiveChange(paused: true)
    }

    /// The App goes on after an erase, so what it holds open in the folder stays; the uploads folder is emptied. Without its
    /// socket it could no longer tell that it serves this library, and until a restart no setting could be saved, which a
    /// restore needs.
    private func deleteEncryptedLocalData() throws {
        try closeStoreForLocalErase()
        let files = FileManager.default, directory = libraryDirectory
        guard files.fileExists(atPath: directory.path) else { return }
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard entries.contains(where: { VaultConfiguration.heldFileNames.contains($0.lastPathComponent) }) else {
            return try files.removeItem(at: directory)
        }
        let uploads = VaultConfiguration.uploadsFolderName
        for entry in entries where entry.lastPathComponent == uploads || !VaultConfiguration.heldFileNames.contains(entry.lastPathComponent) {
            try files.removeItem(at: entry)
        }
        // Made also when it is not there: an erase that stopped right here before is done again from the start.
        try files.createDirectory(at: directory.appendingPathComponent(uploads, isDirectory: true),
                                  withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    private func deleteAllLocalKeyMaterial() throws {
        try deleteAllLocalVaultKeys()
        finishLocalErase()
    }
}
