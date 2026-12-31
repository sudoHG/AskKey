import AppKit
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyAppKit

/// Renders the production Agent access route with the Antigravity row in a
/// hidden management window, in English and Simplified Chinese (#402): the
/// page, Antigravity not found, the confirmation, the connected guide, the
/// reminder turned off in Antigravity and an edited reminder. Each state
/// comes from the real check. Set `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep
/// the PNGs; they go to its `agent-access-antigravity` folder.
@MainActor
final class AgentOnboardingAntigravityRenderTests: AskKeyAppTestCase {
    private enum State: String, CaseIterable {
        case page, notFound = "not-found", confirm, connected, turnedOff = "turned-off", hookEdited = "hook-edited"
    }

    private var renderer: AgentAccessRenderer!
    private var root: URL!

    override func setUp() async throws {
        renderer = try AgentAccessRenderer(folder: "agent-access-antigravity")
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("AskKeyAntigravityRender-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        renderer.cleanUp()
    }

    func testAntigravityRowInBothLanguagesThroughTheManagementWindow() throws {
        let previousLanguage = AppLanguage.current
        defer { AppLanguage.current = previousLanguage }
        var names: [String] = []
        for language in ["en", "zh-Hans"] {
            let tag = language == "en" ? "en" : "zh"
            for (index, state) in State.allCases.enumerated() {
                let model = try renderer.model(
                    language: language, client: .antigravity,
                    report: state == .page ? nil : checkReport(state), in: self
                )
                defer { model.close() }
                assertPresentation(state, session: model.vault.onboarding.session(for: .antigravity))
                let name = "0\(index + 1)-\(tag)-\(state.rawValue)"
                try renderer.render(model, as: name, scrollsToEnd: state != .page)
                names.append(name)
            }
        }
        XCTAssertEqual(try renderer.renderedFiles(), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 12)
    }

    /// The report the real check gives for each state, from a synthetic home.
    /// The MCP side is stubbed; the reminder member is real.
    private func checkReport(_ state: State) throws -> AgentCheckReport {
        let home = root.appendingPathComponent("home-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let helper = home.appendingPathComponent("askkey")
        let connector = AgentClientConnector(home: home, supportDirectory: root.appendingPathComponent("support"),
                                             helperURL: helper)
        let context = try connector.commandDiscoveryContext(for: .antigravity)
        if state == .connected || state == .turnedOff || state == .hookEdited {
            let file = CommandDiscoveryClient.antigravity.hooksURL(home: home)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var document = try XCTUnwrap(JSONSerialization.jsonObject(
                with: CommandDiscoveryClient.antigravity.definition(helper: helper)) as? [String: Any])
            var member = try XCTUnwrap(document["askkey-discovery"] as? [String: Any])
            if state == .turnedOff { member["enabled"] = false }
            if state == .hookEdited { member["PreToolUse"] = [] as [Any] }
            document["askkey-discovery"] = member
            try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let present = state != .confirm
        return try CommandHookOnboardingSetup.check(
            client: .antigravity, hook: context.hook,
            plan: AgentOnboardingPlan(
                client: .antigravity, createdAt: .distantPast, targetIdentity: "Antigravity",
                scopeSummary: "", configurationPresent: false, verifiesOnly: false, preconditionSummary: ""
            ),
            verifyHelper: {},
            hasMCPConfiguration: {
                if state == .notFound { throw AntigravityMCPError.notInstalled }
                return present
            },
            isMCPConnected: { present },
            previewMCP: {},
            hookTurnedOff: { connector.antigravityReminderTurnedOff(context) }
        )
    }

    private func assertPresentation(_ state: State, session: AgentClientOnboardingSession) {
        let presentation = AgentAccessPresentation(client: .antigravity, session: session)
        switch state {
        case .page:
            XCTAssertEqual(presentation.status, .notConnected)
        case .notFound:
            XCTAssertEqual(presentation.status, .notFound)
            XCTAssertEqual(presentation.detail, AgentOnboardingCopy.notFoundDetail(for: .antigravity))
        case .confirm:
            XCTAssertEqual(session.attempt.phase, .readyToConfirm)
            XCTAssertEqual(presentation.notes, AgentOnboardingCopy.confirmationNotes(for: .antigravity))
        case .connected:
            XCTAssertEqual(presentation.status, .connected)
            XCTAssertTrue(presentation.showsConnectedGuide)
            XCTAssertEqual(presentation.notes, [])
        case .turnedOff:
            XCTAssertEqual(session.attempt.failure, .hooksDisabled)
            XCTAssertTrue(presentation.headlineIsDiscoveryStatus)
            XCTAssertEqual(presentation.headline, AgentOnboardingCopy.discoveryStatus(.disabled, for: .antigravity))
            XCTAssertEqual(presentation.detail, AgentOnboardingCopy.message(
                for: .antigravity, failure: .hooksDisabled, change: .notWritten))
        case .hookEdited:
            XCTAssertEqual(session.attempt.failure, .customDiscoveryHook)
            XCTAssertTrue(presentation.headlineIsDiscoveryStatus)
            XCTAssertTrue(presentation.detail.contains("~/.gemini/config/hooks.json"), presentation.detail)
        }
    }
}
