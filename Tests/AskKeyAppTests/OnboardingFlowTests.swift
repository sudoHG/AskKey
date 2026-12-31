import AppKit
import CoreServices
import LocalAuthentication
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

@MainActor
final class OnboardingFlowTests: AppLanguageExperienceTestSupport {
    private func sidebar(_ navigation: ManagementNavigation, clear: @escaping () -> Void = {}) -> CredentialWorkspaceSidebar {
        @Bindable var navigation = navigation
        return CredentialWorkspaceSidebar(
            selectedSection: $navigation.section, route: $navigation.route, allowsCredentialChanges: false,
            clearCredentialSelection: clear
        )
    }

    private let pages: [(CredentialWorkspaceRoute, CredentialWorkspaceSection)] = [
        (.settings, .all), (.agentAccess, .agentAccess), (.pendingRequests, .all),
        (.accessRecords, .accessRecords), (.recycleBin, .recycleBin),
    ]

    func testWelcomeSidebarOpensEachPageOnlyAfterAuthentication() async {
        for completed in [false, true] {
            for (route, section) in pages {
                for accepted in [false, true] {
                    let navigation = ManagementNavigation()
                    let preferences = AppPreferences(defaults: defaults)
                    preferences.hasCompletedOnboarding = completed
                    let login = LoginItemProbe()
                    var prompts = 0
                    let model = makeViewModel(preferences: preferences, login: login, authenticateDeviceOwner: { _ in
                        prompts += 1
                        XCTAssertEqual(navigation.section, section)
                        XCTAssertEqual(navigation.route, route)
                        return accepted ? .authenticated(.allow) : .cancelled
                    })
                    let welcome: SettingsEntryState = completed ? .empty : .onboarding
                    XCTAssertEqual(model.settingsEntryState, welcome)
                    await sidebar(navigation).activateRoute(route, in: model)
                    XCTAssertEqual(prompts, 1)
                    XCTAssertEqual(model.hasManagementSession, accepted)
                    XCTAssertEqual(model.settingsEntryState, accepted ? .management : welcome)
                    XCTAssertEqual(navigation.route, accepted ? route : .library)
                    XCTAssertEqual(navigation.section, accepted ? section : .all)
                    XCTAssertEqual(preferences.hasCompletedOnboarding, completed)
                    XCTAssertTrue(login.setCalls.isEmpty)
                    XCTAssertNil(model.errorMessage)
                }
            }
        }
    }

    func testEmptyLibraryStaysInManagementAfterChoosingAGroup() async {
        for completed in [false, true] {
            for section in [CredentialWorkspaceSection.all, .ungrouped, .named("Synthetic")] {
                let navigation = ManagementNavigation()
                let preferences = AppPreferences(defaults: defaults)
                preferences.hasCompletedOnboarding = completed
                let model = makeViewModel(preferences: preferences, login: LoginItemProbe(),
                                          authenticateDeviceOwner: { _ in .authenticated(.allow) })
                let sidebar = sidebar(navigation)
                await sidebar.activateRoute(.agentAccess, in: model)
                XCTAssertEqual(model.settingsEntryState, .management)
                await sidebar.selectGroup(section, in: model)
                XCTAssertEqual(model.settingsEntryState, .management)
                XCTAssertTrue(model.hasManagementSession)
                XCTAssertEqual(navigation.section, section)
                XCTAssertEqual(navigation.route, .library)
            }
        }
    }

    func testWelcomeLibrarySelectionAsksOnlyAfterTheFirstSave() async {
        for section in [CredentialWorkspaceSection.all, .ungrouped, .named("Synthetic")] {
            for accepted in [false, true] {
                var count = 0
                var prompts = 0
                let model = makeViewModel(
                    preferences: AppPreferences(defaults: defaults), login: LoginItemProbe(),
                    storedCredentialCount: { count },
                    authenticateDeviceOwner: { _ in
                        prompts += 1
                        return accepted ? .authenticated(.allow) : .cancelled
                    }
                )
                let navigation = ManagementNavigation()
                let sidebar = sidebar(navigation)
                await sidebar.selectGroup(section, in: model)
                XCTAssertEqual(model.settingsEntryState, .onboarding)
                XCTAssertEqual(prompts, 0)
                count = 1
                model.refreshCredentialSummary()
                await sidebar.selectGroup(section, in: model)
                XCTAssertEqual(prompts, 1)
                XCTAssertEqual(model.settingsEntryState, accepted ? .management : .onboarding)
                XCTAssertEqual(navigation.section, accepted ? section : .all)
                XCTAssertEqual(navigation.route, .library)
            }
        }
    }

    func testSidebarKeepsFirstDraftUntilAuthenticationSucceeds() async {
        var draft: String? = "Synthetic unfinished name"
        var accepted = false
        let model = makeViewModel(
            preferences: AppPreferences(defaults: defaults), login: LoginItemProbe(),
            authenticateDeviceOwner: { _ in
                XCTAssertNotNil(draft)
                return accepted ? .authenticated(.allow) : .cancelled
            }
        )
        XCTAssertTrue(model.beginOnboardingManagement())
        let sidebar = sidebar(ManagementNavigation()) { draft = nil }
        await sidebar.activateRoute(.settings, in: model)
        XCTAssertNotNil(draft)
        accepted = true
        await sidebar.activateRoute(.settings, in: model)
        XCTAssertNil(draft)
    }

    func testManagementSaveDoesNotNameACredentialOnWelcome() async {
        let model = makeViewModel(preferences: AppPreferences(defaults: defaults), login: LoginItemProbe(),
                                  authenticateDeviceOwner: { _ in .authenticated(.allow) })
        await model.unlockForManagement()
        model.recordOnboardingSave(name: "Synthetic session name", permission: .hidden)
        model.endManagementSession()
        XCTAssertEqual(model.settingsEntryState, .onboarding)
        XCTAssertNil(model.onboardingSavedCredential)
    }

    func testIdleExpiryReturnsToANeutralWelcomePage() async throws {
        for completed in [false, true] {
            let preferences = AppPreferences(defaults: defaults)
            preferences.hasCompletedOnboarding = completed
            let model = VaultViewModel(
                runtimeFileCleanupFailures: { false }, accessRecords: .empty,
                unlockVault: {}, beginManagementSession: { _ in },
                authenticateDeviceOwner: { _ in .authenticated(.allow) },
                preferences: preferences, loginItem: LoginItemProbe().controller(), managementSessionIdleLimit: 0.2,
                agentAccessPolicyOperations: AgentAccessPolicyTestState().operations,
                credentialMutations: .readOnly { ([], [], [], false) }
            )
            model.onboarding = AgentOnboardingCoordinator()
            let navigation = ManagementNavigation()
            await sidebar(navigation).activateRoute(.agentAccess, in: model)
            XCTAssertEqual(model.settingsEntryState, .management)
            _ = NSApplication.shared
            let window = ManagementWindowConfiguration.makeWindow(
                rootView: SettingsView(navigation: navigation).environment(model)
            )
            defer { window.close() }
            window.contentView?.layoutSubtreeIfNeeded()
            navigation.interaction.searchText = "Synthetic search"
            let backup = BackupExportFlow(vault: model)
            backup.confirmation = "DEMO"
            let restore = BackupImportFlow(vault: model)
            restore.recoveryKey = "Synthetic recovery key"
            navigation.interaction.exportFlow = backup
            navigation.interaction.importFlow = restore
            model.renewManagementSession()
            for _ in 0..<200 where model.hasManagementSession || navigation.interaction.hasWorkInProgress {
                try await Task.sleep(for: .milliseconds(10))
                window.contentView?.layoutSubtreeIfNeeded()
            }
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(model.settingsEntryState, completed ? .empty : .onboarding)
            XCTAssertFalse(navigation.interaction.hasWorkInProgress)
            XCTAssertNil(navigation.interaction.importFlow)
            XCTAssertNil(navigation.interaction.exportFlow)
            XCTAssertTrue(restore.recoveryKey.isEmpty)
            XCTAssertTrue(backup.confirmation.isEmpty)
            XCTAssertEqual(navigation.section, .all)
            XCTAssertEqual(navigation.route, .library)
        }
    }

    func testCreateFromAgentAccessStartsInAllCredentials() async throws {
        let model = makeViewModel(preferences: AppPreferences(defaults: defaults), login: LoginItemProbe(),
                                  authenticateDeviceOwner: { _ in .authenticated(.allow) })
        model.onboarding = AgentOnboardingCoordinator()
        let navigation = ManagementNavigation()
        await sidebar(navigation).activateRoute(.agentAccess, in: model)
        _ = NSApplication.shared
        let window = ManagementWindowConfiguration.makeWindow(
            rootView: SettingsView(navigation: navigation).environment(model)
        )
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        model.pendingAddSecret = true
        for _ in 0..<100 where model.pendingAddSecret {
            try await Task.sleep(for: .milliseconds(10))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(navigation.route, .templateChooser)
        XCTAssertEqual(navigation.section, .all)
    }

    func testWelcomeSidebarDestinationsRenderInBothLanguages() async throws {
        for completed in [false, true] {
            let preferences = AppPreferences(defaults: defaults)
            preferences.hasCompletedOnboarding = completed
            var renders = Set<Data>()
            for language in ["en", "zh-Hans"] {
                let model = makeViewModel(preferences: preferences, login: LoginItemProbe(),
                                          authenticateDeviceOwner: { _ in .authenticated(.allow) })
                model.languageMode = language
                model.onboarding = AgentOnboardingCoordinator()
                let navigation = ManagementNavigation()
                let sidebar = sidebar(navigation)
                func check(_ expected: String) throws {
                    let view = SyncSettingsRenderTests.host(
                        SettingsView(navigation: navigation).environment(model).frame(width: 1180, height: 720))
                    let texts = SyncSettingsRenderTests.accessibilityTexts(in: view)
                    XCTAssertTrue(texts.contains(expected), "\(language) missing \(expected)")
                    let png = try SyncSettingsRenderTests.png(RemoteApprovalRenderTests.render(view))
                    XCTAssertGreaterThan(png.count, 8_000)
                    XCTAssertTrue(renders.insert(png).inserted, "\(language) \(expected)")
                }
                try check("welcome-create-credential")
                let destinations: [(CredentialWorkspaceRoute, String)] = [
                    (.settings, "settings-export-backup"),
                    (.agentAccess, "onboarding-review-\(AgentClient.codex.proofID)"),
                    (.pendingRequests, appLocalized("No Pending Requests")),
                    (.accessRecords, appLocalized("No Access Records Yet")),
                    (.recycleBin, appLocalized("Recycle Bin is empty")),
                ]
                for (route, expected) in destinations {
                    await sidebar.activateRoute(route, in: model)
                    XCTAssertEqual(model.settingsEntryState, .management)
                    try check(expected)
                }
                await sidebar.selectGroup(.all, in: model)
                try check("credential-new")
            }
        }
    }

    func testOnboardingCredentialCreationStartsWithoutSystemAuthentication() {
        var authenticationAttempts = 0
        var unlockAttempts = 0
        let login = LoginItemProbe()
        let viewModel = makeViewModel(
            preferences: AppPreferences(defaults: defaults),
            login: login,
            unlockVault: { unlockAttempts += 1 },
            authenticateDeviceOwner: { _ in
                authenticationAttempts += 1
                return .authenticated(.allow)
            }
        )

        XCTAssertTrue(viewModel.beginOnboardingManagement())
        XCTAssertEqual(authenticationAttempts, 0)
        XCTAssertEqual(unlockAttempts, 1)
        XCTAssertFalse(viewModel.isLocked)
        XCTAssertFalse(viewModel.hasManagementSession)
    }

    func testIncompleteOnboardingWithExistingCredentialCanContinueAfterRestart() {
        let login = LoginItemProbe()
        let viewModel = makeViewModel(
            preferences: AppPreferences(defaults: defaults),
            login: login,
            storedCredentialCount: { 1 }
        )

        XCTAssertEqual(viewModel.settingsEntryState, .onboarding)
        XCTAssertEqual(viewModel.onboardingCredentialCount, 1)
        XCTAssertTrue(viewModel.credentials.isEmpty)
        viewModel.completeOnboarding(enableLaunchAtLogin: true)
        XCTAssertTrue(viewModel.hasCompletedOnboarding)
    }

    func testLockedFirstRunChoosesChineseOnboardingBeforeAuthentication() throws {
        var authenticationReasons: [String] = []
        let login = LoginItemProbe()
        let viewModel = makeViewModel(
            preferences: AppPreferences(defaults: defaults),
            login: login,
            authenticateDeviceOwner: { presentation in
                authenticationReasons.append(presentation.reason)
                return .cancelled
            }
        )
        viewModel.languageMode = "zh-Hans"

        XCTAssertEqual(viewModel.settingsEntryState, .onboarding)
        XCTAssertEqual(AppLanguage.localized("Open Ask Key", language: "zh-Hans"), "打开请旨")
        let screenshot = try renderPNG(
            SettingsView()
                .environment(viewModel)
                .environment(\.locale, viewModel.appLocale),
            size: CGSize(width: 1180, height: 720)
        )
        XCTAssertGreaterThan(screenshot.count, 8_000)
        XCTAssertTrue(authenticationReasons.isEmpty)
    }

    func testDailyEmptyAndProtectedLibrariesChooseDistinctEntryStates() async {
        let preferences = AppPreferences(defaults: defaults)
        preferences.hasCompletedOnboarding = true
        var count = 0
        var authenticationAttempts = 0
        let viewModel = makeViewModel(
            preferences: preferences,
            login: LoginItemProbe(),
            storedCredentialCount: { count },
            authenticateDeviceOwner: { _ in
                authenticationAttempts += 1
                return .authenticated(.allow)
            }
        )
        XCTAssertEqual(viewModel.settingsEntryState, .empty)
        XCTAssertEqual(authenticationAttempts, 0)
        count = 2
        viewModel.refreshCredentialSummary()
        XCTAssertEqual(viewModel.settingsEntryState, .locked)
        await viewModel.unlockForManagement()
        XCTAssertEqual(viewModel.settingsEntryState, .management)
        XCTAssertEqual(authenticationAttempts, 1)
        viewModel.lock()
        XCTAssertEqual(viewModel.settingsEntryState, .locked)
    }

    func testDisablingLoginItemAppliesImmediatelyAndNeverTouchesTheRealLoginItemService() throws {
        let login = LoginItemProbe()
        login.enabled = true
        let library = try AgentAccessPolicyTestLibrary()
        defer { try? library.close() }
        let viewModel = makeViewModel(
            preferences: AppPreferences(defaults: defaults),
            login: login,
            agentAccessPolicyOperations: library.operations
        )

        XCTAssertTrue(viewModel.launchAtLogin)
        viewModel.launchAtLogin = false
        XCTAssertEqual(login.setCalls, [false])
        XCTAssertFalse(viewModel.launchAtLogin)

        login.error = LoginItemProbeError.denied
        viewModel.launchAtLogin = true
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertFalse(viewModel.launchAtLogin)
        XCTAssertEqual(login.setCalls, [false])

        viewModel.completeOnboarding(enableLaunchAtLogin: true)
        XCTAssertTrue(viewModel.hasCompletedOnboarding)
        XCTAssertTrue(AppPreferences(defaults: defaults).hasCompletedOnboarding)
        XCTAssertNotNil(viewModel.errorMessage)

        login.error = nil
        viewModel.hasCompletedOnboarding = false
        viewModel.completeOnboarding(enableLaunchAtLogin: true)
        XCTAssertEqual(login.setCalls, [false, true])
        XCTAssertTrue(viewModel.launchAtLogin)
        XCTAssertTrue(viewModel.hasCompletedOnboarding)

        viewModel.defaultTimedAllowanceMinutes = 15
        XCTAssertNil(defaults.object(forKey: "defaultTimedAllowanceMinutes"))
        try library.reopen()
        XCTAssertEqual(try library.vault.agentAccessPolicyState().policy.timedAllowanceMinutes, 15)
    }

    func testCompletingOnboardingWithLaunchAtLoginOffUnregistersAnExistingLoginItem() {
        let login = LoginItemProbe()
        login.enabled = true
        let viewModel = makeViewModel(
            preferences: AppPreferences(defaults: defaults),
            login: login
        )

        viewModel.completeOnboarding(enableLaunchAtLogin: false)

        XCTAssertEqual(login.setCalls, [false])
        XCTAssertFalse(viewModel.launchAtLogin)
        XCTAssertTrue(viewModel.hasCompletedOnboarding)
        XCTAssertTrue(AppPreferences(defaults: defaults).hasCompletedOnboarding)
    }

    func testOnboardingAndSettingsRenderTheSameStateInBothLanguages() throws {
        let login = LoginItemProbe()
        let viewModel = makeViewModel(preferences: AppPreferences(defaults: defaults), login: login)
        viewModel.hasManagementSession = true
        viewModel.isLocked = false

        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("AskKeyLanguageUI-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        viewModel.languageMode = "en"
        let englishOnboarding = try renderPNG(
            FirstRunOnboardingView(onCreateCredential: {}, onImportCredential: {})
                .environment(viewModel)
                .environment(\.locale, viewModel.appLocale),
            size: CGSize(width: 720, height: 780)
        )
        let englishSettings = try renderPNG(
            FrozenSettingsPage()
                .environment(viewModel)
                .environment(\.locale, viewModel.appLocale),
            size: CGSize(width: 776, height: 620)
        )

        viewModel.languageMode = "zh-Hans"
        let chineseOnboarding = try renderPNG(
            FirstRunOnboardingView(onCreateCredential: {}, onImportCredential: {})
                .environment(viewModel)
                .environment(\.locale, viewModel.appLocale),
            size: CGSize(width: 720, height: 780)
        )
        let chineseSettings = try renderPNG(
            FrozenSettingsPage()
                .environment(viewModel)
                .environment(\.locale, viewModel.appLocale),
            size: CGSize(width: 776, height: 620)
        )

        try writePNG(englishOnboarding, to: directory.appendingPathComponent("onboarding-en.png"))
        try writePNG(chineseOnboarding, to: directory.appendingPathComponent("onboarding-zh-Hans.png"))
        try writePNG(englishSettings, to: directory.appendingPathComponent("settings-en.png"))
        try writePNG(chineseSettings, to: directory.appendingPathComponent("settings-zh-Hans.png"))

        XCTAssertGreaterThan(englishOnboarding.count, 8_000)
        XCTAssertGreaterThan(chineseOnboarding.count, 8_000)
        XCTAssertGreaterThan(englishSettings.count, 8_000)
        XCTAssertGreaterThan(chineseSettings.count, 8_000)
        XCTAssertNotEqual(englishOnboarding, chineseOnboarding)
        XCTAssertNotEqual(englishSettings, chineseSettings)
    }
}
