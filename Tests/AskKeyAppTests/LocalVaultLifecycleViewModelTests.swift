import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

@MainActor
final class LocalVaultLifecycleViewModelTests: AskKeyAppTestCase {
    func testAppErasePassesTheSelectedEnglishLanguageToCore() async {
        let recorder = AppEraseRecorder()
        let defaults = UserDefaults(suiteName: "EnglishErase-\(UUID().uuidString)") ?? .standard
        defaults.set("en", forKey: "languageMode")
        let viewModel = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            eraseLocalLibrary: { confirmation, language, authenticator in
                try recorder.erase(
                    confirmation: confirmation,
                    language: language,
                    authenticator: authenticator
                )
            },
            authenticateLocalErase: { reason in recorder.authenticate(reason: reason) },
            preferences: AppPreferences(defaults: defaults),
            credentialMutations: Self.mutations()
        )
        viewModel.isLocked = false
        viewModel.hasManagementSession = true

        let completed = await viewModel.eraseLocalLibrary(confirmation: "ERASE")

        XCTAssertTrue(completed)
        XCTAssertEqual(recorder.eraseAttempts, 1)
    }

    func testAppEraseUsesFreshAuthenticationAndLocksAfterCoreCompletes() async {
        let previousLanguage = AppLanguage.current
        defer { AppLanguage.current = previousLanguage }
        let suiteName = "ChineseErase-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("zh-Hans", forKey: "languageMode")
        let preferences = AppPreferences(defaults: defaults)
        let recorder = AppEraseRecorder()
        let viewModel = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            eraseLocalLibrary: { confirmation, language, authenticator in
                try recorder.erase(
                    confirmation: confirmation,
                    language: language,
                    authenticator: authenticator
                )
            },
            authenticateLocalErase: { reason in recorder.authenticate(reason: reason) },
            preferences: preferences,
            credentialMutations: Self.mutations()
        )
        viewModel.isLocked = false
        viewModel.hasManagementSession = true

        let completed = await viewModel.eraseLocalLibrary(
            confirmation: LocalVaultEraseLanguage.simplifiedChinese.confirmationText
        )

        XCTAssertTrue(completed)
        XCTAssertEqual(recorder.authenticationAttempts, 1)
        XCTAssertEqual(recorder.eraseAttempts, 1)
        XCTAssertTrue(viewModel.isLocked)
        XCTAssertFalse(viewModel.hasManagementSession)
    }

    /// The erase may wait before it deletes anything. A value says that it runs. Another click opens no prompt, one whose prompt
    /// was open already erases nothing, and closing the window changes nothing.
    func testAnEraseThatWaits() async {
        let recorder = AppEraseRecorder(), gate = SyncGate(), prompt = SyncGate()
        let defaults = UserDefaults(suiteName: "WaitingErase-\(UUID().uuidString)") ?? .standard
        defaults.set("en", forKey: "languageMode")
        var prompts = 0, erases = 0
        let viewModel = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            eraseLocalLibrary: { confirmation, language, authenticator in
                // Only the first one waits, or a second one would hang the test.
                erases += 1
                if erases == 1 { await gate.pass() }
                try recorder.erase(confirmation: confirmation, language: language, authenticator: authenticator)
            },
            authenticateLocalErase: { reason in
                prompts += 1
                if prompts == 1 { await prompt.pass() }
                return recorder.authenticate(reason: reason)
            },
            preferences: AppPreferences(defaults: defaults),
            credentialMutations: Self.mutations()
        )
        viewModel.isLocked = false
        viewModel.hasManagementSession = true

        let late = Task { await viewModel.eraseLocalLibrary(confirmation: "ERASE") }
        await prompt.arrived()
        XCTAssertFalse(viewModel.isErasingLocalLibrary)
        let erase = Task { await viewModel.eraseLocalLibrary(confirmation: "ERASE") }
        await gate.arrived()
        XCTAssertTrue(viewModel.isErasingLocalLibrary)
        let again = await viewModel.eraseLocalLibrary(confirmation: "ERASE")
        XCTAssertFalse(again)
        XCTAssertEqual(prompts, 2)
        await prompt.open()
        let isLateErased = await late.value
        XCTAssertFalse(isLateErased)
        viewModel.lock()
        XCTAssertTrue(viewModel.isErasingLocalLibrary)
        XCTAssertEqual(recorder.eraseAttempts, 0)

        await gate.open()
        let isErased = await erase.value
        XCTAssertTrue(isErased)
        XCTAssertFalse(viewModel.isErasingLocalLibrary)
        XCTAssertEqual(recorder.eraseAttempts, 1)
        XCTAssertNil(viewModel.errorMessage)
    }

    /// The vault's session can end before the page's. Then the page locks, and nothing asks for the password over it.
    func testAnEraseWithoutTheVaultsSessionLocksThePageAndAsksForNothing() async {
        let recorder = AppEraseRecorder()
        let viewModel = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            eraseLocalLibrary: { try recorder.erase(confirmation: $0, language: $1, authenticator: $2) },
            authenticateLocalErase: { recorder.authenticate(reason: $0) },
            credentialMutations: Self.mutations(isInSession: false)
        )
        viewModel.isLocked = false
        viewModel.hasManagementSession = true

        let isErased = await viewModel.eraseLocalLibrary(confirmation: "ERASE")

        XCTAssertFalse(isErased)
        XCTAssertFalse(viewModel.hasManagementSession)
        XCTAssertEqual(recorder.authenticationAttempts, 0)
        XCTAssertEqual(recorder.eraseAttempts, 0)
    }

    func testSettingsKeepLocalEraseAndCloudDeletionSeparateAndHonest() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try CredentialManagementSource.read(
            from: root,
            relative: "Sources/AskKeyAppKit/Views/CredentialManagementView.swift"
        )

        XCTAssertTrue(source.contains("Erase Local Data"))
        XCTAssertTrue(source.contains("FrozenEraseConfirmationPresentation.accepts(eraseWord)"))
        XCTAssertTrue(source.contains("confirmation: eraseWord"))
    }

    /// These view models are signed in without the vault, so its session is a stand-in as well.
    private static func mutations(isInSession: Bool = true) -> CredentialWorkspaceMutations {
        var mutations = CredentialWorkspaceMutations.live
        mutations.renewSession = { isInSession }
        return mutations
    }
}

private final class AppEraseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var authenticationAttempts = 0
    private(set) var eraseAttempts = 0

    func authenticate(reason: String) -> ManagementAuthenticator {
        lock.lock(); defer { lock.unlock() }
        authenticationAttempts += 1
        XCTAssertEqual(reason, "Erase the local Ask Key vault")
        return .allow
    }

    func erase(
        confirmation: String,
        language: LocalVaultEraseLanguage,
        authenticator: ManagementAuthenticator
    ) throws {
        lock.lock(); defer { lock.unlock() }
        eraseAttempts += 1
        XCTAssertEqual(language.confirmationText, confirmation)
        XCTAssertTrue(authenticator.confirm(reason: "test"))
    }
}
