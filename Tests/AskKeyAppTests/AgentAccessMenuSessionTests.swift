import AppKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

@MainActor
final class AgentAccessMenuSessionTests: AskKeyAppTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AskKey.pause.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testMenuPauseWorksWhileManagementIsLockedAndDoesNotOpenASession() async {
        var paused = false
        var pauseCalls = 0
        var sessionStarts = 0
        let viewModel = makeViewModel(
            storedCredentialCount: { 2 },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            beginManagementSession: { _ in sessionStarts += 1 },
            isAgentAccessPaused: { paused },
            pauseAgentAccess: { _ in
                pauseCalls += 1
                paused = true
            }
        )
        viewModel.completeOnboarding(enableLaunchAtLogin: false)

        XCTAssertTrue(viewModel.isLocked)
        XCTAssertFalse(viewModel.hasManagementSession)
        await viewModel.pauseAgentAccess()

        XCTAssertEqual(pauseCalls, 1)
        XCTAssertTrue(viewModel.isAgentAccessPaused)
        XCTAssertFalse(viewModel.hasManagementSession)
        XCTAssertEqual(sessionStarts, 0)
        XCTAssertEqual(viewModel.settingsEntryState, .locked)
    }

    func testResumeAuthenticationCancelLeavesAccessPausedAndManagementLocked() async {
        var paused = true
        var resumeCalls = 0
        let viewModel = makeViewModel(
            storedCredentialCount: { 1 },
            authenticateDeviceOwner: { _ in .cancelled },
            isAgentAccessPaused: { paused },
            resumeAgentAccess: { _ in
                resumeCalls += 1
                paused = false
            }
        )
        viewModel.isAgentAccessPaused = true

        await viewModel.resumeAgentAccess()

        XCTAssertEqual(resumeCalls, 0)
        XCTAssertTrue(viewModel.isAgentAccessPaused)
        XCTAssertFalse(viewModel.hasManagementSession)
        XCTAssertTrue(viewModel.isLocked)
    }

    func testSuccessfulResumeDoesNotUnlockManagement() async {
        var paused = true
        let viewModel = makeViewModel(
            storedCredentialCount: { 1 },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            isAgentAccessPaused: { paused },
            resumeAgentAccess: { _ in paused = false }
        )
        viewModel.completeOnboarding(enableLaunchAtLogin: false)
        viewModel.isAgentAccessPaused = true

        await viewModel.resumeAgentAccess()

        XCTAssertFalse(viewModel.isAgentAccessPaused)
        XCTAssertFalse(viewModel.hasManagementSession)
        XCTAssertTrue(viewModel.isLocked)
        XCTAssertEqual(viewModel.settingsEntryState, .locked)
    }

    func testRefreshSyncsPauseStateWhileManagementIsLocked() {
        let viewModel = makeViewModel(
            storedCredentialCount: { 3 },
            isAgentAccessPaused: { true }
        )

        XCTAssertTrue(viewModel.isLocked)
        XCTAssertFalse(viewModel.isAgentAccessPaused)
        viewModel.refresh()
        XCTAssertTrue(viewModel.isAgentAccessPaused)
        XCTAssertTrue(viewModel.credentials.isEmpty)
        XCTAssertFalse(viewModel.hasManagementSession)
    }

    /// The vault's session can end before the page's, for example behind a system prompt or while the Mac sleeps. Then the page
    /// locks instead of refusing every step. A step that is refused while the session runs only says so.
    func testThePageLocksOnceTheVaultsSessionHasEnded() async {
        var hasEnded = false, endsDuringTheStep = false, renewals = 0
        let viewModel = makeViewModel(
            storedCredentialCount: { 2 },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            createText: {
                if endsDuringTheStep { hasEnded = true }
                throw VaultError.managementAuthenticationRequired
            },
            renewSession: { renewals += 1; return !hasEnded }
        )
        viewModel.completeOnboarding(enableLaunchAtLogin: false)
        await viewModel.unlockForManagement()
        let input = TextCredentialInput(name: "SYNTHETIC", value: "synthetic", permission: .ask)

        viewModel.addTextCredential(input)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.settingsEntryState, .management)

        viewModel.errorMessage = nil
        endsDuringTheStep = true
        viewModel.addTextCredential(input)
        XCTAssertFalse(viewModel.hasManagementSession)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.settingsEntryState, .locked)

        (hasEnded, endsDuringTheStep) = (false, false)
        await viewModel.unlockForManagement()
        XCTAssertEqual(viewModel.settingsEntryState, .management)

        // A sheet reports each sign of the person this way. The vault's limit starts again with it, or the page locks.
        renewals = 0
        viewModel.renewBackupActivity()
        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(viewModel.settingsEntryState, .management)
        hasEnded = true
        viewModel.renewBackupActivity()
        XCTAssertEqual(viewModel.settingsEntryState, .locked)
    }

    /// Unlock, or a connection to a client, that finds the vault's session over asks at once. It takes no second click.
    func testAStepThatNeedsASessionAsksAgainOnceTheVaultsHasEnded() async {
        var hasEnded = false, prompts = 0
        let viewModel = makeViewModel(
            storedCredentialCount: { 2 },
            authenticateDeviceOwner: { _ in
                prompts += 1
                hasEnded = false
                return .authenticated(.allow)
            },
            renewSession: { !hasEnded }
        )
        viewModel.completeOnboarding(enableLaunchAtLogin: false)
        await viewModel.unlockForManagement()
        await viewModel.unlockForManagement()
        XCTAssertEqual(prompts, 1, "the session runs")

        hasEnded = true
        await viewModel.unlockForManagement()
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(viewModel.settingsEntryState, .management)

        hasEnded = true
        let outcome = await viewModel.authenticateForOnboardingWrite()
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(prompts, 3)
        XCTAssertTrue(viewModel.hasManagementSession)
    }

    func testEmptyOnboardingIdleShowsLockedWorkbenchWithoutClosingWindows() {
        let viewModel = makeViewModel(storedCredentialCount: { 0 })
        viewModel.sessionTimeoutSeconds = 0.05

        XCTAssertEqual(viewModel.settingsEntryState, .onboarding)
        XCTAssertTrue(viewModel.beginOnboardingManagement())
        XCTAssertFalse(viewModel.isLocked)
        XCTAssertFalse(viewModel.hasManagementSession)

        let expired = expectation(description: "onboarding idle lock")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertTrue(viewModel.isLocked)
            XCTAssertFalse(viewModel.hasManagementSession)
            XCTAssertTrue(viewModel.credentials.isEmpty)
            XCTAssertEqual(viewModel.settingsEntryState, .locked)
            expired.fulfill()
        }
        wait(for: [expired], timeout: 1)
    }

    func testManagementIdleKeepsWindowStateAsLockedWorkbench() async {
        let viewModel = makeViewModel(
            storedCredentialCount: { 2 },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            managementSessionIdleLimit: 0.05
        )
        viewModel.completeOnboarding(enableLaunchAtLogin: false)
        await viewModel.unlockForManagement()
        XCTAssertEqual(viewModel.settingsEntryState, .management)

        let expired = expectation(description: "management idle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertFalse(viewModel.hasManagementSession)
            XCTAssertEqual(viewModel.settingsEntryState, .locked)
            expired.fulfill()
        }
        await fulfillment(of: [expired], timeout: 1)
    }

    func testLockDoesNotCloseVisibleWindows() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/AskKeyAppKit/VaultViewModel.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            source.contains("closeVisibleSurfaces"),
            "Idle lock must keep the management window on the locked workbench."
        )
    }

    private func makeViewModel(
        storedCredentialCount: @escaping () throws -> Int,
        authenticateDeviceOwner: (@MainActor (ManagementAuthenticationPresentation) async -> ManagementAuthenticationResult)? = nil,
        beginManagementSession: @escaping (ManagementAuthenticator) throws -> Void = { _ in },
        isAgentAccessPaused: @escaping () throws -> Bool = { false },
        pauseAgentAccess: @escaping (ManagementAuthenticator) throws -> Void = { _ in },
        resumeAgentAccess: @escaping (ManagementAuthenticator) throws -> Void = { _ in },
        createText: @escaping () throws -> Void = { throw VaultError.managementAuthenticationRequired },
        renewSession: @escaping () -> Bool = { true },
        managementSessionIdleLimit: TimeInterval = Vault.managementSessionIdleLimit
    ) -> VaultViewModel {
        var mutations = CredentialWorkspaceMutations.readOnly { ([], [], [], false) }.counting(storedCredentialCount)
        mutations.createText = { _ in try createText() }
        mutations.renewSession = renewSession
        return VaultViewModel(
            runtimeFileCleanupFailures: { false },
            accessRecords: .empty,
            eraseLocalLibrary: { _, _, _ in },
            unlockVault: {},
            beginManagementSession: beginManagementSession,
            beginOnboardingManagementSession: {},
            authenticateDeviceOwner: authenticateDeviceOwner,
            preferences: AppPreferences(defaults: defaults),
            loginItem: LoginItemController(isEnabled: { false }, setEnabled: { _ in }),
            managementSessionIdleLimit: managementSessionIdleLimit,
            agentAccessPolicyOperations: .init(
                load: {
                    var policy = AgentAccessPolicy.defaults
                    policy.paused = try isAgentAccessPaused()
                    return .init(policy: policy, needsRecovery: false)
                },
                setReadAuthentication: { _, _ in throw VaultError.managementAuthenticationRequired },
                setTimedAllowance: { _, _ in throw VaultError.managementAuthenticationRequired }
            ),
            pauseAgentAccess: pauseAgentAccess,
            resumeAgentAccess: resumeAgentAccess,
            credentialMutations: mutations
        )
    }

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
