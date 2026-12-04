import AskKeyVault

/// What the owner can do with an erase journal the App could not verify.
struct LocalEraseReviewOperations {
    var confirm: (ManagementAuthenticator) throws -> Void
    var discard: () throws -> Void

    static var live: Self {
        Self(
            confirm: { try Vault.shared.confirmUnverifiedLocalErase(using: $0) },
            discard: { try Vault.shared.discardUnverifiedLocalErase() }
        )
    }
}

extension VaultViewModel {
    /// Shows the review page in place of every other management state.
    /// Agent access stays stopped until the owner chooses.
    func presentUnverifiedLocalErase() {
        localEraseNeedsReview = true
        refreshAgentAccessPauseState()
    }

    /// Erases after fresh system authentication, as Settings' erase does.
    @discardableResult
    func confirmUnverifiedLocalErase() async -> Bool {
        let reason = ManagementAuthenticationAction.eraseLibrary.reasonKey
        let authenticator: ManagementAuthenticator
        if let authenticateLocalErase {
            authenticator = await authenticateLocalErase(reason)
        } else {
            guard let confirmed = await confirmDeviceOwner(reason: reason) else { return false }
            authenticator = confirmed
        }
        do {
            try localEraseReview.confirm(authenticator)
        } catch {
            presentError(error)
            refreshAgentAccessPauseState()
            return false
        }
        localEraseNeedsReview = false
        lock()
        refreshAgentAccessStateAfterErase()
        retryBrokerStart?()
        return true
    }

    /// Keeps the library: removes the journal, then starts Agent access again
    /// and reopens a library this process had already loaded.
    func keepLibraryAfterUnverifiedErase() {
        do {
            try localEraseReview.discard()
        } catch {
            presentError(error)
            return
        }
        localEraseNeedsReview = false
        retryBrokerStart?()
        do {
            try unlockVaultImpl()
        } catch {
            presentError(error)
        }
        refreshAgentAccessPauseState()
    }
}
