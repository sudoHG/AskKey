import Foundation
import XCTest
import AskKeyIntegrations
@testable import AskKeyAppKit

/// The GitHub Copilot row on the Agent access page (#399): every status and
/// discovery readiness, its failure copy and its notes, in both languages.
@MainActor
final class AgentAccessPresentationCopilotTests: AskKeyAppTestCase {
    private var previousLanguage = "en"

    override func setUp() {
        super.setUp()
        previousLanguage = AppLanguage.current
        AppLanguage.current = "en"
    }

    override func tearDown() {
        AppLanguage.current = previousLanguage
        super.tearDown()
    }

    func testCopilotRowComesAfterTheExistingFour() {
        XCTAssertEqual(AgentClient.allCases, [.claudeCode, .codex, .cursor, .grok, .copilot])
        XCTAssertEqual(AgentClient.copilot.rawValue, "GitHub Copilot")
        XCTAssertEqual(AgentClient.copilot.proofID, "copilot")
        XCTAssertEqual(AgentClient.copilot.discoveryClient, .copilot)
        XCTAssertTrue(AgentClient.copilot.isAutomatic)
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(appLocalized(AgentClient.copilot.rawValue), "GitHub Copilot")
    }

    func testEveryStatusOfTheCopilotRow() {
        let notChecked = AgentAccessPresentation(client: .copilot, session: .idle)
        XCTAssertEqual(notChecked.status, .notChecked)
        XCTAssertEqual(notChecked.actionTitle(expanded: false), "Connect…")
        XCTAssertEqual(notChecked.headline, "Check whether GitHub Copilot is on this Mac")
        XCTAssertEqual(notChecked.notes, [])

        let notFound = AgentAccessPresentation(
            client: .copilot, session: session(phase: .needsAction, failure: .cliMissing)
        )
        XCTAssertEqual(notFound.status, .notFound)
        XCTAssertEqual(notFound.headline, "GitHub Copilot was not found on this Mac")
        XCTAssertTrue(notFound.detail.hasPrefix("Install or open GitHub Copilot, then check again."))

        let notConnected = AgentAccessPresentation(
            client: .copilot, session: session(phase: .needsAction, result: result(.notConfigured, nil))
        )
        XCTAssertEqual(notConnected.status, .notConnected)
        XCTAssertEqual(notConnected.headline, "GitHub Copilot needs attention")
        XCTAssertEqual(notConnected.detail, "GitHub Copilot is not connected to Ask Key yet. Check again to set it up.")

        let connected = AgentAccessPresentation(
            client: .copilot, session: session(phase: .completed, result: result(.verifiedConnected, .configured))
        )
        XCTAssertEqual(connected.status, .connected)
        XCTAssertNil(connected.currentStep)
        XCTAssertTrue(connected.showsConnectedGuide)
        XCTAssertEqual(connected.headline, "GitHub Copilot is connected")
        XCTAssertEqual(connected.detail, "Start a new GitHub Copilot session to use it. Try this:")
        XCTAssertEqual(connected.actionTitle(expanded: false), "Show details")

        // As a failed check reports it: discovery was never read.
        let needsAttention = AgentAccessPresentation(
            client: .copilot,
            session: session(phase: .needsAction, failure: .entryOverridden, result: result(.notConfigured, .unavailable))
        )
        XCTAssertEqual(needsAttention.status, .needsAttention)
        XCTAssertFalse(needsAttention.headlineIsDiscoveryStatus)
        XCTAssertEqual(needsAttention.headline, "GitHub Copilot needs attention")
        XCTAssertEqual(needsAttention.actionTitle(expanded: false), "Review")
        XCTAssertFalse(needsAttention.showsConnectedGuide)
    }

    func testEveryDiscoveryReadinessOfTheCopilotRow() {
        let all: [CredentialDiscoveryReadiness] = [.enabled, .configured, .missing, .disabled, .untrusted,
                                                   .unavailable, .notOffered]
        for readiness in all {
            let ready = readiness == .configured || readiness == .enabled
            XCTAssertEqual(AgentOnboardingCopy.isDiscoveryReady(readiness, for: .copilot), ready, "\(readiness)")
            let presentation = AgentAccessPresentation(
                client: .copilot, session: session(phase: .completed, result: result(.verifiedConnected, readiness))
            )
            XCTAssertEqual(presentation.status, ready ? .connected : .needsAttention, "\(readiness)")
            XCTAssertEqual(presentation.showsConnectedGuide, ready, "\(readiness)")
            XCTAssertEqual(presentation.headlineIsDiscoveryStatus, !ready, "\(readiness)")
            if !ready {
                XCTAssertEqual(presentation.headline, AgentOnboardingCopy.discoveryStatus(readiness, for: .copilot))
                XCTAssertEqual(presentation.detail,
                               "MCP is connected, but credential discovery is not verified. Check again to finish setup.")
            }
        }
        let missing = AgentAccessPresentation(
            client: .copilot,
            session: session(phase: .needsAction, failure: .discoverySetupFailed, result: result(.verifiedConnected, .missing))
        )
        XCTAssertEqual(missing.headline, "Credential discovery is not installed")
        XCTAssertEqual(missing.currentStep, .check)
    }

    func testCopilotFailureCopyIsOneSentenceInBothLanguages() {
        let english: [(AgentOnboardingFailure, String)] = [
            (.entryOverridden, "Another GitHub Copilot configuration overrides Ask Key; remove its askkey entry, then check again."),
            (.entryDisabled, "Ask Key is turned off in GitHub Copilot; turn it on, then check again."),
            (.customDiscoveryHook, "Ask Key's hook file ~/.copilot/hooks/askkey-discovery.json is outdated or was edited; delete it, then check again."),
        ]
        let chinese: [(AgentOnboardingFailure, String)] = [
            (.entryOverridden, "另一份 GitHub Copilot 配置覆盖了请旨，删除其中的 askkey 后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
            (.entryDisabled, "请旨在 GitHub Copilot 中已停用，启用后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
            (.customDiscoveryHook, "请旨的钩子文件 ~/.copilot/hooks/askkey-discovery.json 已过期或被改动，删除后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
        ]
        for (failure, expected) in english {
            let message = AgentOnboardingCopy.message(for: .copilot, failure: failure, change: .notWritten)
            XCTAssertEqual(message, expected)
            XCTAssertFalse(message.dropLast().contains(". "), "One sentence: \(message)")
            let presentation = AgentAccessPresentation(
                client: .copilot, session: session(phase: .needsAction, failure: failure)
            )
            XCTAssertEqual(presentation.status, .needsAttention)
            XCTAssertEqual(presentation.detail, expected)
        }
        AppLanguage.current = "zh-Hans"
        for (failure, expected) in chinese {
            let message = AgentOnboardingCopy.message(for: .copilot, failure: failure, change: .notWritten)
            XCTAssertEqual(message, expected)
            XCTAssertEqual(message.filter { $0 == "。" }.count, 1, message) // i18n-literal: Count the Chinese full stop.
        }
        // Claude Code keeps its own copy for a customized hook.
        XCTAssertEqual(
            AgentOnboardingCopy.message(for: .claudeCode, failure: .customDiscoveryHook, change: .notWritten),
            "请旨的命令钩子已被修改。请检查客户端设置中的钩子，然后再次检查。" // i18n-literal: Assert the Simplified Chinese catalog value.
        )
    }

    func testConnectingSaysApprovedCommandsRunOutsideCopilotsSandbox() {
        var pending = session(phase: .readyToConfirm, result: result(.notConfigured, .missing))
        pending.plan = AgentOnboardingPlan(
            client: .copilot, createdAt: .distantPast, targetIdentity: "GitHub Copilot",
            scopeSummary: "Synthetic scope", configurationPresent: false, verifiesOnly: false,
            preconditionSummary: "Synthetic precondition"
        )
        let presentation = AgentAccessPresentation(client: .copilot, session: pending)
        XCTAssertEqual(presentation.currentStep, .confirm)
        XCTAssertEqual(presentation.headline, "Confirm the changes to GitHub Copilot")
        XCTAssertEqual(presentation.notes, ["Commands you approve run outside GitHub Copilot's sandbox."])
        for client in AgentClient.allCases where client != .copilot {
            XCTAssertEqual(AgentAccessPresentation(client: client, session: pending).notes, [], client.rawValue)
        }
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(AgentAccessPresentation(client: .copilot, session: pending).notes,
                       ["你批准的命令会在 GitHub Copilot 的沙盒之外运行。"]) // i18n-literal: Assert the Simplified Chinese catalog value.
    }

    func testConnectedGuideNamesTheOrganizationPolicyAndVSCodeSandbox() {
        let connected = session(phase: .completed, result: result(.verifiedConnected, .configured))
        XCTAssertEqual(AgentAccessPresentation(client: .copilot, session: connected).notes, [
            "Copilot Business and Enterprise need the organization policy “MCP servers in Copilot” turned on.",
            "Ask Key doesn't work while VS Code's agent sandbox is on.",
        ])
        for client in AgentClient.allCases where client != .copilot {
            XCTAssertEqual(AgentAccessPresentation(client: client, session: connected).notes, [], client.rawValue)
        }
        // Notes belong to the connected guide, not to a collapsed connected row.
        let collapsed = session(phase: .explanation, result: result(.verifiedConnected, .configured))
        XCTAssertEqual(AgentAccessPresentation(client: .copilot, session: collapsed).notes, [])

        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(AgentAccessPresentation(client: .copilot, session: connected).notes, [
            "Copilot Business 和 Enterprise 需要组织开启“MCP servers in Copilot”策略。", // i18n-literal: Assert the Simplified Chinese catalog value.
            "VS Code 的 Agent 沙盒开启时，请旨无法使用。", // i18n-literal: Assert the Simplified Chinese catalog value.
        ])
        XCTAssertEqual(AgentAccessPresentation(client: .copilot, session: connected).detail,
                       "新开一个 GitHub Copilot 会话就能用。可以这样试：") // i18n-literal: Assert the Simplified Chinese catalog value.
    }

    func testRecoveryNotesNameTheFilesTheWriterKept() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let backup = home.appendingPathComponent("Library/Application Support/AskKey Dev/client-backups/copilot/copilot-mcp-synthetic.bak")
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/.copilot/mcp-config.json.synthetic")
        var locked = session(phase: .recoveryRequired, failure: .restoreFailed)
        locked.attempt.changeStatus = .restoreFailed
        locked.attempt.recoveryFiles = AgentRecoveryFiles(backup: backup, preserved: preserved)
        let presentation = AgentAccessPresentation(client: .copilot, session: locked)
        XCTAssertTrue(presentation.offersRecoveryNotes)
        XCTAssertTrue(presentation.offersIssueLink)

        let plain = AgentOnboardingCopy.recoveryNotes(for: .copilot)
        let notes = AgentOnboardingCopy.recoveryNotes(for: .copilot, files: locked.attempt.recoveryFiles)
        XCTAssertEqual(notes, plain
            + " The original settings are in ~/Library/Application Support/AskKey Dev/client-backups/copilot/copilot-mcp-synthetic.bak."
            + " A copy saved by another program is in /tmp/askkey-synthetic/.copilot/mcp-config.json.synthetic.")
        XCTAssertEqual(
            AgentOnboardingCopy.recoveryNotes(for: .copilot, files: AgentRecoveryFiles(backup: nil, preserved: nil)),
            plain
        )

        AppLanguage.current = "zh-Hans"
        let chinese = AgentOnboardingCopy.recoveryNotes(for: .copilot, files: locked.attempt.recoveryFiles)
        XCTAssertTrue(chinese.hasPrefix(AgentOnboardingCopy.recoveryNotes(for: .copilot)), chinese)
        XCTAssertTrue(chinese.hasSuffix(
            "原始设置在 ~/Library/Application Support/AskKey Dev/client-backups/copilot/copilot-mcp-synthetic.bak。" // i18n-literal: Assert the Simplified Chinese catalog value.
                + "另一个程序同时保存的副本在 /tmp/askkey-synthetic/.copilot/mcp-config.json.synthetic。" // i18n-literal: Assert the Simplified Chinese catalog value.
        ), chinese)
    }

    private func result(_ outcome: AgentKnownOutcome, _ discovery: CredentialDiscoveryReadiness?) -> AgentLastKnownResult {
        AgentLastKnownResult(outcome: outcome, checkedAt: .distantPast, targetSummary: "GitHub Copilot", discovery: discovery)
    }

    private func session(
        phase: AgentOnboardingPhase,
        failure: AgentOnboardingFailure? = nil,
        result: AgentLastKnownResult? = nil
    ) -> AgentClientOnboardingSession {
        AgentClientOnboardingSession(
            lastKnownResult: result,
            attempt: AgentOnboardingAttempt(phase: phase, failure: failure, changeStatus: .notWritten, message: ""),
            operationID: nil,
            plan: nil
        )
    }
}
