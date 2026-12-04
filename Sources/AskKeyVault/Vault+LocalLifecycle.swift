import CryptoKit
import Foundation

extension Vault {
    public func eraseLocalLibrary(
        confirmation: String,
        language: LocalVaultEraseLanguage,
        using authenticator: ManagementAuthenticator
    ) throws {
        try requireManagementSession()
        try makeLocalEraseCoordinator().erase(
            confirmation: confirmation,
            language: language,
            using: authenticator
        )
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
    /// system authentication. Management stays locked while a journal exists,
    /// so this does not need a management session.
    public func confirmUnverifiedLocalErase(using authenticator: ManagementAuthenticator) throws {
        try makeLocalEraseCoordinator().confirmUnverifiedErase(using: authenticator)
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

    private func deleteEncryptedLocalData() throws {
        try closeStoreForLocalErase()
        let directory = libraryDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    private func deleteAllLocalKeyMaterial() throws {
        try deleteAllLocalVaultKeys()
        finishLocalErase()
    }
}
