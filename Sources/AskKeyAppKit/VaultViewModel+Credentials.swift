import SwiftUI
import AskKeyVault

extension VaultViewModel {
    func presentError(_ error: Error) {
        if error as? LocalVaultEraseError == .unverifiedJournal { return presentUnverifiedLocalErase() }
        if KeychainFailureDisposition.classify(error) == .cancelled {
            errorMessage = nil
            return
        }
        // A system prompt that stays open can outlast the vault's session. The page locks, and is unlocked there.
        if hasManagementSession, case VaultError.managementAuthenticationRequired = error, !credentialMutations.renewSession() {
            return endManagementSession()
        }
        errorMessage = UserFacingCopy.message(for: error)
    }

    @discardableResult
    func refreshCredentialSummary() -> Bool {
        var countRefreshed = true
        do { onboardingCredentialCount = try storedCredentialCountImpl() }
        catch {
            presentError(error)
            countRefreshed = false
        }
        let workspaceRefreshed = reloadCredentials()
        return countRefreshed && workspaceRefreshed
    }

    @discardableResult
    func reloadCredentialAccessRecords() -> Bool {
        guard !isLocked, hasManagementSession else {
            credentialAccessRecords = []
            return false
        }
        do {
            credentialAccessRecords = try accessRecords.list()
            return true
        } catch {
            credentialAccessRecords = []
            presentError(error)
            return false
        }
    }

    func clearCredentialAccessRecords() async {
        guard !isLocked, hasManagementSession else {
            credentialAccessRecords = []
            presentError(VaultError.managementAuthenticationRequired)
            return
        }
        renewSession()
        renewManagementSession()
        let reason = "Clear Ask Key access records"
        let generation = managementAuthorizationGeneration
        let authenticator: ManagementAuthenticator
        if let authenticateCredentialAccessRecordClear {
            authenticator = await authenticateCredentialAccessRecordClear(reason)
        } else {
            guard let confirmed = await confirmDeviceOwner(reason: reason) else { return }
            authenticator = confirmed
        }
        guard generation == managementAuthorizationGeneration, !Task.isCancelled else { return }
        clearCredentialAccessRecords(using: authenticator)
    }

    func clearCredentialAccessRecords(using authenticator: ManagementAuthenticator) {
        guard !isLocked, hasManagementSession else {
            credentialAccessRecords = []
            presentError(VaultError.managementAuthenticationRequired)
            return
        }
        do {
            try accessRecords.clear(authenticator)
            reloadCredentialAccessRecords()
        } catch {
            presentError(error)
        }
    }

    @discardableResult
    func reloadCredentials() -> Bool {
        credentialReloads += 1
        refreshAgentAccessPauseState()
        guard !isLocked, hasManagementSession else {
            credentials = []
            recycledCredentials = []
            storedCredentialGroups = []
            credentialAccessRecords = []
            return false
        }
        do {
            let snapshot = try loadCredentialWorkspaceImpl()
            show(snapshot.credentials, recycled: snapshot.recycled, groups: snapshot.groups)
            onboardingCredentialCount = try storedCredentialCountImpl()
            if snapshot.accessRecordWriteFailure {
                errorMessage = "Ask Key could not save an access record. Credential operations continue, and this warning will remain until recording succeeds."
            }
            if let issue = credentialMutations.componentMetadataIssue() { presentError(issue) }
            return true
        } catch {
            credentials = []
            recycledCredentials = []
            storedCredentialGroups = []
            revealedCredential = nil
            presentError(error)
            return false
        }
    }

    /// Shows what another Mac or an agent has changed, unless `isWelcome` says no by the time it is read. Off the main thread,
    /// because a pass of sync may hold the database. If it fails, the lists stay as they are, and nothing is said.
    func reloadChangedCredentials(ifStill isWelcome: () -> Bool) async {
        guard !isLocked, hasManagementSession else { return }
        let (generation, reloads) = (managementAuthorizationGeneration, credentialReloads)
        let (load, count) = (loadCredentialWorkspaceImpl, storedCredentialCountImpl)
        let result = await Task.detached { Result { (try load(), try count()) } }.value
        guard case .success(let (snapshot, stored)) = result, isWelcome(), generation == managementAuthorizationGeneration,
              reloads == credentialReloads else { return }
        show(snapshot.credentials, recycled: snapshot.recycled, groups: snapshot.groups)
        onboardingCredentialCount = stored
    }

    private func show(_ credentials: [ManagedTextCredential], recycled: [ManagedTextCredential], groups: [String]) {
        self.credentials = credentials
        recycledCredentials = recycled
        storedCredentialGroups = groups
        // A cached reveal stays only while the row it was read from is current.
        if let revealed = revealedCredential, !(credentials + recycled).contains(where: {
            $0.id == revealed.id && $0.rowTag == revealed.rowTag
        }) {
            revealedCredential = nil
        }
    }

    func makeSyncDecisions() -> SyncConflictViewModel {
        SyncConflictViewModel(
            calls: credentialMutations.syncDecisions,
            hasSession: { [weak self] in self.map { $0.hasManagementSession && !$0.isLocked } ?? false },
            authenticate: { [weak self] reason in
                guard let self else { return .cancelled }
                renewSession()
                renewManagementSession()
                return await deviceOwnerAuthentication(reason: reason)
            },
            noteActivity: { [weak self] in self?.renewBackupActivity() }
        )
    }

    func createCredentialGroup(_ name: String) {
        do {
            try credentialMutations.createCredentialGroup(name)
            reloadCredentials()
        } catch {
            presentError(error)
        }
    }

    func deleteCredentialGroup(_ name: String) {
        do {
            try credentialMutations.deleteCredentialGroup(name)
            reloadCredentials()
        } catch {
            presentError(error)
        }
    }

    func moveCredential(_ credential: ManagedTextCredential, toGroup groupName: String?) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.updateCredentialGroup(credential.id, credential.rowTag, groupName)
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    func updateCredentialPermission(
        _ credential: ManagedTextCredential,
        permission: CredentialPermission
    ) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.updateCredentialPermission(credential.id, credential.rowTag, permission)
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    @discardableResult
    func updateCredentialMetadata(
        id: String,
        expectedTag: CredentialRowTag,
        name: String,
        usageInstructions: String,
        groupName: String?,
        permission: CredentialPermission,
        expiresAt: Date?
    ) -> Bool {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.updateCredentialMetadata(
                id,
                expectedTag,
                name,
                usageInstructions,
                groupName,
                permission,
                expiresAt
            )
            reloadCredentials()
            return true
        } catch {
            presentCredentialWriteError(error)
            return false
        }
    }

    func restoreRecycledCredential(_ credential: ManagedTextCredential) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.restoreRecycled(credential.id, credential.rowTag)
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    func permanentlyDeleteRecycledCredential(_ credential: ManagedTextCredential) async {
        renewSession()
        renewManagementSession()
        guard let authenticator = await confirmDeviceOwner(
            reason: ManagementAuthenticationAction.permanentlyDelete.reasonKey
        ) else { return }
        do {
            try credentialMutations.permanentlyDeleteRecycled(credential.id, credential.rowTag, authenticator)
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    func pauseAgentAccess() async {
        guard let authenticator = await confirmDeviceOwner(
            reason: CredentialManagementCopy.pauseReason
        ) else { return }
        do {
            try pauseAgentAccessImpl(authenticator)
            refreshAgentAccessPauseState()
        } catch {
            presentError(error)
            refreshAgentAccessPauseState()
        }
    }

    func resumeAgentAccess() async {
        refreshAgentAccessPauseState()
        if let componentMetadataFailure { presentError(componentMetadataFailure); return }
        guard preflightAgentAccessPolicyChange() else { return }
        guard let authenticator = await confirmDeviceOwner(
            reason: CredentialManagementCopy.resumeReason
        ) else { return }
        do {
            try resumeAgentAccessImpl(authenticator)
            refreshAgentAccessPauseState()
        } catch {
            presentError(error)
            refreshAgentAccessPauseState()
        }
    }

    @discardableResult
    func eraseLocalLibrary(confirmation: String) async -> Bool {
        guard !isErasingLocalLibrary else { return false }
        renewSession()
        // Ends the page's session if the vault's is over. No prompt opens over a locked page.
        renewManagementSession()
        guard !isLocked, hasManagementSession else {
            presentError(VaultError.managementAuthenticationRequired)
            return false
        }
        let reason = "Erase the local Ask Key vault"
        let generation = managementAuthorizationGeneration
        let authenticator: ManagementAuthenticator
        if let authenticateLocalErase {
            authenticator = await authenticateLocalErase(reason)
        } else {
            guard let confirmed = await confirmDeviceOwner(reason: reason) else { return false }
            authenticator = confirmed
        }
        // Asked again, because two clicks may each have opened a prompt.
        guard generation == managementAuthorizationGeneration, !Task.isCancelled, !isErasingLocalLibrary else { return false }
        isErasingLocalLibrary = true
        defer { isErasingLocalLibrary = false }
        do {
            try await eraseLocalLibraryImpl(confirmation, localEraseLanguage, authenticator)
            lock()
            refreshAgentAccessStateAfterErase()
            return true
        } catch {
            presentError(error)
            refreshAgentAccessPauseState()
            return false
        }
    }

    func addTextCredential(_ input: TextCredentialInput) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.createText(input)
            recordOnboardingSave(name: input.name, permission: input.permission)
            onboardingCredentialCount = try storedCredentialCountImpl()
            revealedCredential = nil
            reloadCredentials()
        } catch {
            presentError(error)
        }
    }

    @discardableResult
    func addBundleCredential(_ input: BundleCredentialInput) -> Bool {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.createBundle(input)
            recordOnboardingSave(name: input.name, permission: input.permission)
            onboardingCredentialCount = try storedCredentialCountImpl()
            revealedCredential = nil
            reloadCredentials()
            return true
        } catch {
            presentError(error)
            return false
        }
    }

    @discardableResult
    func updateBundleCredential(id: String, expectedTag: CredentialRowTag, _ input: BundleCredentialInput) -> Bool {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.updateBundle(id, expectedTag, input)
            revealedCredential = nil
            reloadCredentials()
            return true
        } catch {
            presentCredentialWriteError(error)
            return false
        }
    }

    func replaceImportedBundleCredential(
        id: String,
        expectedTag: CredentialRowTag,
        components: [CredentialComponentInput]
    ) async -> Bool {
        renewSession()
        renewManagementSession()
        guard let authenticator = await confirmDeviceOwner(
            reason: ManagementAuthenticationAction.replaceImportedCredential.reasonKey
        ) else { return false }
        do {
            try credentialMutations.replaceImportedBundle(id, expectedTag, components, authenticator)
            revealedCredential = nil
            reloadCredentials()
            return true
        } catch {
            presentCredentialWriteError(error)
            return false
        }
    }

    func updateTextCredential(id: String, expectedTag: CredentialRowTag, _ input: TextCredentialInput) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.updateText(id, expectedTag, input)
            revealedCredential = nil
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    func addFileCredential(_ input: FileCredentialInput) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.createFile(input)
            recordOnboardingSave(name: input.name, permission: input.permission)
            onboardingCredentialCount = try storedCredentialCountImpl()
            revealedCredential = nil
            reloadCredentials()
        } catch {
            presentError(error)
        }
    }

    func updateFileCredential(id: String, expectedTag: CredentialRowTag, _ input: FileCredentialInput) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.updateFile(id, expectedTag, input)
            revealedCredential = nil
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    func deleteTextCredential(_ credential: ManagedTextCredential) {
        renewSession()
        renewManagementSession()
        do {
            try credentialMutations.deleteText(credential.id, credential.rowTag)
            if revealedCredential?.id == credential.id {
                revealedCredential = nil
            }
            reloadCredentials()
        } catch {
            presentCredentialWriteError(error)
        }
    }

    /// A write against a row that changed since its view loaded it saves
    /// nothing; the workspace reloads so the views show the current version,
    /// and no previously revealed value stays on screen.
    func presentCredentialWriteError(_ error: Error) {
        guard case VaultError.credentialChanged = error else { return presentError(error) }
        revealedCredential = nil
        reloadCredentials()
        errorMessage = UserFacingCopy.managementCredentialChanged
    }

    func revealTextCredential(_ credential: ManagedTextCredential) async -> ManagedTextCredential? {
        renewSession()
        renewManagementSession()
        guard let authenticator = await confirmDeviceOwner(
            reason: CredentialManagementCopy.revealReason
        ) else { return nil }
        do {
            let revealed = try credentialMutations.revealText(credential.id, authenticator)
            revealedCredential = revealed
            return revealed
        } catch {
            presentError(error)
            return nil
        }
    }

    func copyTextCredentialValue(_ credential: ManagedTextCredential) {
        Task { @MainActor in
            guard let revealed = await revealTextCredential(credential) else { return }
            if credential.payloadKind == .file {
                guard let bytes = revealed.fileBytes,
                      let value = String(data: bytes, encoding: .utf8) else { return }
                clipboard.copy(value, clearAfter: clipboardClearSeconds)
                return
            }
            guard let value = revealed.value else { return }
            clipboard.copy(value, clearAfter: clipboardClearSeconds)
        }
    }

    func copyCredentialComponent(
        _ credential: ManagedTextCredential,
        componentName: String
    ) {
        Task { @MainActor in
            guard let revealed = await revealTextCredential(credential),
                  let component = revealed.components.first(where: { $0.name == componentName }) else {
                return
            }
            switch component.value {
            case .text(let value):
                clipboard.copy(value, clearAfter: clipboardClearSeconds)
            case .file(_, let bytes):
                guard let value = String(data: bytes, encoding: .utf8) else { return }
                clipboard.copy(value, clearAfter: clipboardClearSeconds)
            case nil:
                return
            }
        }
    }

    var credentialGroups: [String] {
        Array(Set(storedCredentialGroups + credentials.compactMap(\.groupName))).sorted()
    }

    func confirmDeviceOwner(reason: String) async -> ManagementAuthenticator? {
        let result = await deviceOwnerAuthentication(reason: reason)
        guard !Task.isCancelled else { return nil }
        errorMessage = result.messageKey.map { appLocalized($0) }
        if case .authenticated(let authenticator) = result { return authenticator }
        return nil
    }

    func deviceOwnerAuthentication(reason: String, arguments: [String] = []) async -> ManagementAuthenticationResult {
        guard !Task.isCancelled else { return .cancelled }
        let generation = managementAuthorizationGeneration
        let id = UUID()
        let cancellation = ManagementAuthenticationCancellation()
        managementAuthentications[id] = cancellation
        defer { managementAuthentications[id] = nil }
        let presentation = ManagementAuthenticationPresentation.current(reason: reason, arguments: arguments)
        if let authenticateDeviceOwner {
            let result = await authenticateDeviceOwner(presentation)
            guard generation == managementAuthorizationGeneration,
                  !cancellation.isCancelled, !Task.isCancelled else { return .cancelled }
            return result
        }
        let outcome = await authenticationRunner.authenticate(
            presentation: presentation,
            cancellation: cancellation
        )
        guard generation == managementAuthorizationGeneration,
              !cancellation.isCancelled, !Task.isCancelled else { return .cancelled }
        return ManagementAuthenticationResult(outcome)
    }
}
