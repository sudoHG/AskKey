import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

/// On a Mac in a synced library an empty library has no first-run allowance
/// (credential-sync spec → Permissions). Its first-run actions open the
/// management session instead of stopping at an error.
@MainActor
final class OnboardingMemberUnlockTests: AskKeyAppTestCase {
    private final class Prompts {
        var asked = 0
        var sessions = 0
    }

    private func makeModel(_ prompts: Prompts, answer: ManagementAuthenticationResult) -> VaultViewModel {
        let defaults = UserDefaults(suiteName: "OnboardingMemberUnlock-\(UUID().uuidString)")!
        let model = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            accessRecords: .empty,
            eraseLocalLibrary: { _, _, _ in },
            unlockVault: {},
            beginManagementSession: { _ in prompts.sessions += 1 },
            beginOnboardingManagementSession: { throw VaultError.managementAuthenticationRequired },
            authenticateDeviceOwner: { _ in
                prompts.asked += 1
                return answer
            },
            preferences: AppPreferences(defaults: defaults),
            loginItem: LoginItemController(isEnabled: { false }, setEnabled: { _ in }),
            agentAccessPolicyOperations: AgentAccessPolicyTestState().operations,
            credentialMutations: CredentialWorkspaceMutations.readOnly { ([], [], [], false) }
        )
        model.hasCompletedOnboarding = true
        model.isLocked = false
        model.showsLockedWorkbench = false
        return model
    }

    /// Lets the unlock task run, for at most two seconds.
    private func settle(until done: () -> Bool) async {
        for _ in 0..<200 where !done() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testAnEmptyMemberLibraryOpensTheManagementSession() async {
        let prompts = Prompts()
        let model = makeModel(prompts, answer: .authenticated(.allow))
        XCTAssertEqual(model.settingsEntryState, .empty)

        XCTAssertFalse(model.beginOnboardingManagement(), "the first-run action itself does not continue")
        XCTAssertNil(model.errorMessage)
        await settle { model.hasManagementSession }
        XCTAssertEqual(prompts.asked, 1)
        XCTAssertEqual(prompts.sessions, 1)
        XCTAssertEqual(model.settingsEntryState, .management)
        XCTAssertNil(model.errorMessage)
    }

    func testCancellingTheSessionLeavesTheEmptyLibraryPage() async {
        let prompts = Prompts()
        let model = makeModel(prompts, answer: .cancelled)

        XCTAssertFalse(model.beginOnboardingManagement())
        await settle { prompts.asked > 0 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(prompts.asked, 1)
        XCTAssertEqual(prompts.sessions, 0)
        XCTAssertFalse(model.hasManagementSession)
        XCTAssertEqual(model.settingsEntryState, .empty)
        XCTAssertNil(model.errorMessage)
    }
}
