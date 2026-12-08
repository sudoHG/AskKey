import Foundation
import XCTest
import AskKeyIntegrations
@testable import AskKeyAppKit

/// The OpenCode row on the Agent access page (#404): every status and
/// discovery readiness, its failure copy and its no-reminder line, in both
/// languages.
@MainActor
final class AgentAccessPresentationOpenCodeTests: AskKeyAppTestCase {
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

    func testOpenCodeRowComesAfterAntigravity() throws {
        let antigravity = try XCTUnwrap(AgentClient.allCases.firstIndex(of: .antigravity))
        XCTAssertEqual(AgentClient.allCases.firstIndex(of: .opencode), antigravity + 1)
        XCTAssertEqual(AgentClient.allCases.last, .opencode)
        XCTAssertEqual(AgentClient.opencode.rawValue, "OpenCode")
        XCTAssertEqual(AgentClient.opencode.proofID, "opencode")
        XCTAssertNil(AgentClient.opencode.discoveryClient)
        XCTAssertTrue(AgentClient.opencode.startsSessions)
        XCTAssertTrue(AgentClient.opencode.isAutomatic)
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(appLocalized(AgentClient.opencode.rawValue), "OpenCode")
    }

    func testEveryStatusOfTheOpenCodeRow() {
        let notChecked = AgentAccessPresentation(client: .opencode, session: .idle)
        XCTAssertEqual(notChecked.status, .notChecked)
        XCTAssertEqual(notChecked.actionTitle(expanded: false), "Connect…")
        XCTAssertEqual(notChecked.headline, "Check whether OpenCode is on this Mac")
        XCTAssertEqual(notChecked.notes, [])

        let notFound = AgentAccessPresentation(
            client: .opencode, session: session(phase: .needsAction, failure: .cliMissing,
                                                result: result(.notConfigured, .notOffered))
        )
        XCTAssertEqual(notFound.status, .notFound)
        XCTAssertEqual(notFound.headline, "OpenCode was not found on this Mac")
        XCTAssertEqual(
            notFound.detail,
            "Install the opencode CLI, then check again. Before changing anything, Ask Key shows you what will change."
        )
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(
            AgentAccessPresentation(client: .opencode, session: session(phase: .needsAction, failure: .cliMissing)).detail,
            "安装 opencode CLI 后再检查一次。改动前，请旨会先给你看要改什么。" // i18n-literal: Assert the Simplified Chinese catalog value.
        )
        AppLanguage.current = "en"

        let notConnected = AgentAccessPresentation(
            client: .opencode, session: session(phase: .needsAction, result: result(.notConfigured, .notOffered))
        )
        XCTAssertEqual(notConnected.status, .notConnected)
        XCTAssertEqual(notConnected.detail, "OpenCode is not connected to Ask Key yet. Check again to set it up.")

        let connected = AgentAccessPresentation(
            client: .opencode, session: session(phase: .completed, result: result(.verifiedConnected, .notOffered))
        )
        XCTAssertEqual(connected.status, .connected)
        XCTAssertNil(connected.currentStep)
        XCTAssertTrue(connected.showsConnectedGuide)
        XCTAssertFalse(connected.headlineIsDiscoveryStatus)
        XCTAssertEqual(connected.headline, "OpenCode is connected")
        XCTAssertEqual(connected.detail, "Start a new OpenCode session to use it. Try this:")
        XCTAssertEqual(connected.actionTitle(expanded: false), "Show details")

        // An existing entry that did not pass the check leads with the failure, not discovery.
        let unverified = AgentAccessPresentation(
            client: .opencode,
            session: session(phase: .needsAction, failure: .verificationFailed,
                             result: result(.existingConfigUnverified, .notOffered))
        )
        XCTAssertEqual(unverified.status, .needsAttention)
        XCTAssertFalse(unverified.headlineIsDiscoveryStatus)
        XCTAssertEqual(unverified.headline, "OpenCode needs attention")
        XCTAssertEqual(unverified.detail,
                       "Existing configuration is present, but this verification did not pass. Nothing was changed.")

        let disabled = AgentAccessPresentation(
            client: .opencode,
            session: session(phase: .needsAction, failure: .entryDisabled, result: result(.notConfigured, .notOffered))
        )
        XCTAssertEqual(disabled.status, .needsAttention)
        XCTAssertFalse(disabled.headlineIsDiscoveryStatus)
        XCTAssertEqual(disabled.headline, "OpenCode needs attention")
        XCTAssertEqual(disabled.detail, "The askkey entry in OpenCode is turned off; review it, then check again.")
        XCTAssertEqual(disabled.actionTitle(expanded: false), "Review")
    }

    func testOnlyNotOfferedDiscoveryIsReadyForOpenCode() {
        let all: [CredentialDiscoveryReadiness] = [.enabled, .configured, .missing, .disabled, .untrusted,
                                                   .unavailable, .notOffered]
        for readiness in all {
            let ready = readiness == .notOffered
            XCTAssertEqual(AgentOnboardingCopy.isDiscoveryReady(readiness, for: .opencode), ready, "\(readiness)")
            let presentation = AgentAccessPresentation(
                client: .opencode,
                session: session(phase: .completed, result: result(.verifiedConnected, readiness))
            )
            XCTAssertEqual(presentation.status, ready ? .connected : .needsAttention, "\(readiness)")
            XCTAssertEqual(presentation.showsConnectedGuide, ready, "\(readiness)")
        }
        // No other client takes the absence of a reminder as ready.
        for client in AgentClient.allCases where client != .opencode {
            XCTAssertFalse(AgentOnboardingCopy.isDiscoveryReady(.notOffered, for: client), client.rawValue)
        }
    }

    func testOpenCodeFailureCopyIsOneSentenceInBothLanguages() {
        let english: [(AgentOnboardingFailure, String)] = [
            (.entryDisabled, "The askkey entry in OpenCode is turned off; review it, then check again."),
            (.entryOverridden, "Another OpenCode configuration overrides Ask Key's askkey entry; review it, then check again."),
        ]
        let chinese: [(AgentOnboardingFailure, String)] = [
            (.entryDisabled, "OpenCode 中的 askkey 条目已停用，核对后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
            (.entryOverridden, "另一份 OpenCode 配置覆盖了请旨的 askkey 条目，核对后重新检查。"), // i18n-literal: Assert the Simplified Chinese catalog value.
        ]
        for (failure, expected) in english {
            let message = AgentOnboardingCopy.message(for: .opencode, failure: failure, change: .notWritten)
            XCTAssertEqual(message, expected)
            XCTAssertFalse(message.dropLast().contains(". "), "One sentence: \(message)")
            XCTAssertFalse(message.contains("remove"), message)
        }
        AppLanguage.current = "zh-Hans"
        for (failure, expected) in chinese {
            let message = AgentOnboardingCopy.message(for: .opencode, failure: failure, change: .notWritten)
            XCTAssertEqual(message, expected)
            XCTAssertEqual(message.filter { $0 == "。" }.count, 1, message) // i18n-literal: Count the Chinese full stop.
        }
    }

    func testConfirmingAddsTheEntryWithoutClientNotes() {
        var pending = session(phase: .readyToConfirm, result: result(.notConfigured, .notOffered))
        pending.plan = AgentOnboardingPlan(
            client: .opencode, createdAt: .distantPast, targetIdentity: "OpenCode",
            scopeSummary: "Synthetic scope", configurationPresent: false, verifiesOnly: false,
            preconditionSummary: "Synthetic precondition"
        )
        let presentation = AgentAccessPresentation(client: .opencode, session: pending)
        XCTAssertEqual(presentation.currentStep, .confirm)
        XCTAssertEqual(presentation.headline, "Confirm the changes to OpenCode")
        XCTAssertEqual(presentation.detail, "Synthetic scope")
        // OpenCode has no sandbox to step outside of.
        XCTAssertEqual(presentation.notes, [])
        XCTAssertEqual(AgentOnboardingCopy.confirmationNotes(for: .opencode), [])
    }

    func testConnectedGuideSaysThereIsNoReminderBeforeSSH() {
        let note = AgentOnboardingCopy.reminderNote(for: .opencode)
        XCTAssertEqual(note.plainText, "No reminder before SSH in this client")
        XCTAssertEqual(note.plainText, AgentOnboardingCopy.discoveryStatus(.notOffered, for: .opencode))
        XCTAssertFalse(note.runs.contains(where: \.isArgument))
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(AgentOnboardingCopy.reminderNote(for: .opencode).plainText,
                       "此客户端不提供 SSH 前提醒") // i18n-literal: Assert the Simplified Chinese catalog value.
        XCTAssertEqual(
            AgentAccessPresentation(
                client: .opencode, session: session(phase: .completed, result: result(.verifiedConnected, .notOffered))
            ).detail,
            "新开一个 OpenCode 会话就能用。可以这样试：" // i18n-literal: Assert the Simplified Chinese catalog value.
        )
    }

    func testRecoveryNotesNameTheFilesTheWriterKept() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let backup = home.appendingPathComponent(
            "Library/Application Support/AskKey Dev/client-backups/opencode/opencode-json-synthetic.bak"
        )
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/.config/opencode/.askkey-opencode-json-synthetic")
        var locked = session(phase: .recoveryRequired, failure: .restoreFailed)
        locked.attempt.changeStatus = .restoreFailed
        locked.attempt.recoveryFiles = AgentRecoveryFiles(backup: backup, preserved: preserved)
        let presentation = AgentAccessPresentation(client: .opencode, session: locked)
        XCTAssertTrue(presentation.offersRecoveryNotes)
        XCTAssertTrue(presentation.offersIssueLink)
        XCTAssertEqual(presentation.headline, "The original OpenCode settings could not be restored")

        let plain = AgentOnboardingCopy.recoveryNotes(for: .opencode)
        XCTAssertEqual(
            AgentOnboardingCopy.recoveryNotes(for: .opencode, files: locked.attempt.recoveryFiles),
            plain
                + " The original settings are in ~/Library/Application Support/AskKey Dev/client-backups/opencode/opencode-json-synthetic.bak."
                + " A copy saved by another program is in /tmp/askkey-synthetic/.config/opencode/.askkey-opencode-json-synthetic."
        )
    }

    private func result(_ outcome: AgentKnownOutcome, _ discovery: CredentialDiscoveryReadiness?) -> AgentLastKnownResult {
        AgentLastKnownResult(outcome: outcome, checkedAt: .distantPast, targetSummary: "OpenCode", discovery: discovery)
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
