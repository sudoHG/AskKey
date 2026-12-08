import Foundation
import XCTest
import AskKeyIntegrations
@testable import AskKeyAppKit

/// The Antigravity row on the Agent access page (#402): every status and
/// discovery readiness, its failure copy, its notes and its reminder line,
/// in both languages.
@MainActor
final class AgentAccessPresentationAntigravityTests: AskKeyAppTestCase {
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

    func testAntigravityRowComesAfterGitHubCopilot() throws {
        let copilot = try XCTUnwrap(AgentClient.allCases.firstIndex(of: .copilot))
        XCTAssertEqual(AgentClient.allCases.firstIndex(of: .antigravity), copilot + 1)
        XCTAssertEqual(AgentClient.antigravity.rawValue, "Antigravity")
        XCTAssertEqual(AgentClient.antigravity.proofID, "antigravity")
        XCTAssertEqual(AgentClient.antigravity.discoveryClient, .antigravity)
        XCTAssertTrue(AgentClient.antigravity.startsSessions)
        XCTAssertTrue(AgentClient.antigravity.isAutomatic)
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(appLocalized(AgentClient.antigravity.rawValue), "Antigravity")
    }

    func testEveryStatusOfTheAntigravityRow() {
        let notChecked = AgentAccessPresentation(client: .antigravity, session: .idle)
        XCTAssertEqual(notChecked.status, .notChecked)
        XCTAssertEqual(notChecked.actionTitle(expanded: false), "Connect…")
        XCTAssertEqual(notChecked.headline, "Check whether Antigravity is on this Mac")
        XCTAssertEqual(notChecked.notes, [])

        let notFound = AgentAccessPresentation(
            client: .antigravity, session: session(phase: .needsAction, failure: .cliMissing)
        )
        XCTAssertEqual(notFound.status, .notFound)
        XCTAssertEqual(notFound.headline, "Antigravity was not found on this Mac")
        XCTAssertEqual(
            notFound.detail,
            "Install the agy CLI or the Antigravity app, then check again. Before changing anything, Ask Key shows you what will change."
        )
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(
            AgentAccessPresentation(client: .antigravity, session: session(phase: .needsAction, failure: .cliMissing)).detail,
            "安装 agy CLI 或 Antigravity 应用后再检查一次。改动前，请旨会先给你看要改什么。" // i18n-literal: Assert the Simplified Chinese catalog value.
        )
        AppLanguage.current = "en"

        let notConnected = AgentAccessPresentation(
            client: .antigravity, session: session(phase: .needsAction, result: result(.notConfigured, nil))
        )
        XCTAssertEqual(notConnected.status, .notConnected)
        XCTAssertEqual(notConnected.detail, "Antigravity is not connected to Ask Key yet. Check again to set it up.")

        let connected = AgentAccessPresentation(
            client: .antigravity, session: session(phase: .completed, result: result(.verifiedConnected, .configured))
        )
        XCTAssertEqual(connected.status, .connected)
        XCTAssertNil(connected.currentStep)
        XCTAssertTrue(connected.showsConnectedGuide)
        XCTAssertEqual(connected.headline, "Antigravity is connected")
        XCTAssertEqual(connected.detail, "Start a new Antigravity session to use it. Try this:")
        XCTAssertEqual(connected.actionTitle(expanded: false), "Show details")

        // As a failed check reports it: discovery was never read.
        let needsAttention = AgentAccessPresentation(
            client: .antigravity,
            session: session(phase: .needsAction, failure: .entryDisabled, result: result(.notConfigured, .unavailable))
        )
        XCTAssertEqual(needsAttention.status, .needsAttention)
        XCTAssertFalse(needsAttention.headlineIsDiscoveryStatus)
        XCTAssertEqual(needsAttention.headline, "Antigravity needs attention")
        XCTAssertEqual(needsAttention.detail, "The askkey entry in Antigravity is turned off; review it, then check again.")
        XCTAssertEqual(needsAttention.actionTitle(expanded: false), "Review")
    }

    func testEveryDiscoveryReadinessOfTheAntigravityRow() {
        let all: [CredentialDiscoveryReadiness] = [.enabled, .configured, .missing, .disabled, .untrusted,
                                                   .unavailable, .notOffered]
        for readiness in all {
            let ready = readiness == .configured || readiness == .enabled
            XCTAssertEqual(AgentOnboardingCopy.isDiscoveryReady(readiness, for: .antigravity), ready, "\(readiness)")
            let presentation = AgentAccessPresentation(
                client: .antigravity,
                session: session(phase: .completed, result: result(.verifiedConnected, readiness))
            )
            XCTAssertEqual(presentation.status, ready ? .connected : .needsAttention, "\(readiness)")
            XCTAssertEqual(presentation.showsConnectedGuide, ready, "\(readiness)")
            XCTAssertEqual(presentation.headlineIsDiscoveryStatus, !ready, "\(readiness)")
            if !ready {
                XCTAssertEqual(presentation.headline, AgentOnboardingCopy.discoveryStatus(readiness, for: .antigravity))
                XCTAssertEqual(presentation.detail,
                               "MCP is connected, but credential discovery is not verified. Check again to finish setup.")
            }
        }
        // The reminder turned off in Antigravity, as the check reports it.
        let turnedOff = AgentAccessPresentation(
            client: .antigravity,
            session: session(phase: .needsAction, failure: .hooksDisabled, result: result(.verifiedConnected, .disabled))
        )
        XCTAssertEqual(turnedOff.status, .needsAttention)
        XCTAssertTrue(turnedOff.headlineIsDiscoveryStatus)
        XCTAssertEqual(turnedOff.headline, "Credential discovery is disabled")
        XCTAssertEqual(turnedOff.detail, "Ask Key's reminder is turned off in Antigravity; turn it on, then check again.")
    }

    func testAntigravityFailureCopyIsOneSentenceInBothLanguages() {
        let english: [(AgentOnboardingFailure, String)] = [
            (.hooksDisabled, "Ask Key's reminder is turned off in Antigravity; turn it on, then check again."),
            (.customDiscoveryHook, "Ask Key's askkey-discovery hook in ~/.gemini/config/hooks.json was edited; restore or remove it, then check again."),
            (.entryDisabled, "The askkey entry in Antigravity is turned off; review it, then check again."),
        ]
        let chinese: [(AgentOnboardingFailure, String)] = [
            (.hooksDisabled, "请旨的提醒在 Antigravity 中已关闭，打开后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
            (.customDiscoveryHook, "~/.gemini/config/hooks.json 中请旨的 askkey-discovery 钩子已被改动，恢复或删除后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
            (.entryDisabled, "Antigravity 中的 askkey 条目已停用，核对后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
        ]
        for (failure, expected) in english {
            let message = AgentOnboardingCopy.message(for: .antigravity, failure: failure, change: .notWritten)
            XCTAssertEqual(message, expected)
            XCTAssertFalse(message.dropLast().contains(". "), "One sentence: \(message)")
        }
        AppLanguage.current = "zh-Hans"
        for (failure, expected) in chinese {
            let message = AgentOnboardingCopy.message(for: .antigravity, failure: failure, change: .notWritten)
            XCTAssertEqual(message, expected)
            XCTAssertEqual(message.filter { $0 == "。" }.count, 1, message) // i18n-literal: Count the Chinese full stop.
        }
        // Claude Code keeps its own copy for disabled hooks.
        XCTAssertEqual(
            AgentOnboardingCopy.message(for: .claudeCode, failure: .hooksDisabled, change: .notWritten),
            appLocalized("Claude Code hooks are disabled. Re-enable hooks in Claude Code, then check again.")
        )
    }

    func testConnectingSaysApprovedCommandsRunOutsideAntigravitysSandbox() {
        var pending = session(phase: .readyToConfirm, result: result(.notConfigured, .missing))
        pending.plan = AgentOnboardingPlan(
            client: .antigravity, createdAt: .distantPast, targetIdentity: "Antigravity",
            scopeSummary: "Synthetic scope", configurationPresent: false, verifiesOnly: false,
            preconditionSummary: "Synthetic precondition"
        )
        let presentation = AgentAccessPresentation(client: .antigravity, session: pending)
        XCTAssertEqual(presentation.currentStep, .confirm)
        XCTAssertEqual(presentation.headline, "Confirm the changes to Antigravity")
        XCTAssertEqual(presentation.notes, ["Commands you approve run outside Antigravity's sandbox."])
        for client in [AgentClient.claudeCode, .codex, .cursor, .grok] {
            XCTAssertEqual(AgentAccessPresentation(client: client, session: pending).notes, [], client.rawValue)
        }
        // The reviewed hook is a session reminder, not the SSH check.
        XCTAssertEqual(CommandHookOnboardingSetup.reviewedHookDescription(for: .antigravity),
                       "Each new Antigravity session starts with a reminder to check Ask Key before SSH.")
        XCTAssertEqual(CommandHookOnboardingSetup.reviewedHookDescription(for: .copilot),
                       CommandHookOnboardingSetup.reviewedHookDescription)
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(AgentAccessPresentation(client: .antigravity, session: pending).notes,
                       ["你批准的命令会在 Antigravity 的沙盒之外运行。"]) // i18n-literal: Assert the Simplified Chinese catalog value.
        XCTAssertEqual(CommandHookOnboardingSetup.reviewedHookDescription(for: .antigravity),
                       "每个新的 Antigravity 会话开始时，都会提醒 Agent 在 SSH 前先查一下请旨。") // i18n-literal: Assert the Simplified Chinese catalog value.
    }

    func testConnectedReminderLineDescribesTheSessionStartReminder() {
        let note = AgentOnboardingCopy.reminderNote(for: .antigravity)
        XCTAssertEqual(note.plainText,
                       "Reminder is on: each new Antigravity session starts with a note to check Ask Key before SSH.")
        XCTAssertFalse(note.runs.contains(where: \.isArgument))
        XCTAssertFalse(note.plainText.dropLast().contains(". "), note.plainText)
        for client in AgentClient.allCases where client != .antigravity && client != .opencode {
            XCTAssertEqual(AgentOnboardingCopy.reminderNote(for: client), AgentOnboardingCopy.sshReminderNote,
                           client.rawValue)
        }
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(AgentOnboardingCopy.reminderNote(for: .antigravity).plainText,
                       "提醒已开启：每个新的 Antigravity 会话开始时，都会提醒 Agent 在 SSH 前先查一下请旨。") // i18n-literal: Assert the Simplified Chinese catalog value.
        XCTAssertEqual(
            AgentAccessPresentation(
                client: .antigravity, session: session(phase: .completed, result: result(.verifiedConnected, .configured))
            ).detail,
            "新开一个 Antigravity 会话就能用。可以这样试：" // i18n-literal: Assert the Simplified Chinese catalog value.
        )
    }

    func testRecoveryNotesNameTheFilesTheWriterKept() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let backup = home.appendingPathComponent(
            "Library/Application Support/AskKey Dev/client-backups/antigravity/antigravity-mcp-synthetic.bak"
        )
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/.gemini/config/.askkey-antigravity-mcp-synthetic")
        var locked = session(phase: .recoveryRequired, failure: .restoreFailed)
        locked.attempt.changeStatus = .restoreFailed
        locked.attempt.recoveryFiles = AgentRecoveryFiles(backup: backup, preserved: preserved)
        let presentation = AgentAccessPresentation(client: .antigravity, session: locked)
        XCTAssertTrue(presentation.offersRecoveryNotes)
        XCTAssertTrue(presentation.offersIssueLink)
        XCTAssertEqual(presentation.headline, "The original Antigravity settings could not be restored")

        let plain = AgentOnboardingCopy.recoveryNotes(for: .antigravity)
        XCTAssertEqual(
            AgentOnboardingCopy.recoveryNotes(for: .antigravity, files: locked.attempt.recoveryFiles),
            plain
                + " The original settings are in ~/Library/Application Support/AskKey Dev/client-backups/antigravity/antigravity-mcp-synthetic.bak."
                + " A copy saved by another program is in /tmp/askkey-synthetic/.gemini/config/.askkey-antigravity-mcp-synthetic."
        )
        AppLanguage.current = "zh-Hans"
        XCTAssertTrue(
            AgentOnboardingCopy.recoveryNotes(for: .antigravity, files: AgentRecoveryFiles(backup: nil, preserved: preserved))
                .hasSuffix("另一个程序同时保存的副本在 /tmp/askkey-synthetic/.gemini/config/.askkey-antigravity-mcp-synthetic。") // i18n-literal: Assert the Simplified Chinese catalog value.
        )
    }

    private func result(_ outcome: AgentKnownOutcome, _ discovery: CredentialDiscoveryReadiness?) -> AgentLastKnownResult {
        AgentLastKnownResult(outcome: outcome, checkedAt: .distantPast, targetSummary: "Antigravity", discovery: discovery)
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
