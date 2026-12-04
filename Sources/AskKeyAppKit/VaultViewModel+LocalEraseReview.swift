import AskKeyVault

/// Why the erase review replaces management.
enum LocalEraseReviewMode: Equatable {
    /// A journal the App could not verify: erase again or keep the library.
    case unverified
    /// An erase the owner confirmed began and stopped: only erasing again
    /// resolves it, because part of the library may already be gone.
    case unfinished
}

/// What the owner can do with an erase journal.
struct LocalEraseReviewOperations {
    var confirm: (ManagementAuthenticator) throws -> Void
    var discard: () throws -> Void
    var hasUnfinishedErase: () -> Bool = { false }
    var resumeDeviceServices: @MainActor () async -> Void = {}

    static var live: Self {
        Self(
            confirm: { try Vault.shared.confirmUnverifiedLocalErase(using: $0) },
            discard: { try Vault.shared.discardUnverifiedLocalErase() },
            hasUnfinishedErase: { Vault.shared.hasUnfinishedLocalErase() },
            // Launch could not open the device identity while the journal existed.
            resumeDeviceServices: { await DeviceServicesHost.coordinator?.devicesOpened() }
        )
    }
}

extension VaultViewModel {
    /// Shows the review page in place of every other management state.
    /// Agent access stays stopped until the owner chooses.
    func presentUnverifiedLocalErase() {
        localEraseReviewMode = .unverified
        refreshAgentAccessPauseState()
    }

    /// Erases after fresh system authentication, as Settings' erase does.
    /// An erase that fails after it began leaves only erasing again.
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
            try localEraseOperations.confirm(authenticator)
        } catch {
            presentError(error)
            if localEraseOperations.hasUnfinishedErase() { localEraseReviewMode = .unfinished }
            refreshAgentAccessPauseState()
            return false
        }
        localEraseReviewMode = nil
        lock()
        refreshAgentAccessStateAfterErase()
        retryBrokerStart?()
        return true
    }

    /// Keeps the library: removes the journal, then starts Agent access and
    /// the device services again and reopens a library this process had
    /// already loaded. An erase that already began is never discarded or
    /// continued here; the page then offers only erasing again.
    func keepLibraryAfterUnverifiedErase() async {
        do {
            try localEraseOperations.discard()
        } catch LocalVaultEraseError.eraseUnfinished {
            localEraseReviewMode = .unfinished
            return
        } catch {
            presentError(error)
            return
        }
        localEraseReviewMode = nil
        retryBrokerStart?()
        do {
            try unlockVaultImpl()
        } catch {
            presentError(error)
        }
        refreshAgentAccessPauseState()
        await localEraseOperations.resumeDeviceServices()
    }
}
