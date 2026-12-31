import AppKit
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyAppKit

/// Renders the production Agent access route with the GitHub Copilot row in
/// a hidden management window, in English and Simplified Chinese (#399): the
/// page, the confirmation, the connected guide, an overridden entry and an
/// edited hook file. Each state comes from the real check. Set
/// `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs; they go to its
/// `agent-access-copilot` folder.
@MainActor
final class AgentOnboardingCopilotRenderTests: AskKeyAppTestCase {
    private enum State: String, CaseIterable {
        case page, confirm, connected, overridden, hookEdited = "hook-edited"
    }

    private var renderer: AgentAccessRenderer!
    private var root: URL!

    override func setUp() async throws {
        renderer = try AgentAccessRenderer(folder: "agent-access-copilot")
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("AskKeyCopilotRender-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        renderer.cleanUp()
    }

    func testCopilotRowInBothLanguagesThroughTheManagementWindow() throws {
        let previousLanguage = AppLanguage.current
        defer { AppLanguage.current = previousLanguage }
        var names: [String] = []
        for language in ["en", "zh-Hans"] {
            let tag = language == "en" ? "en" : "zh"
            for (index, state) in State.allCases.enumerated() {
                let model = try renderer.model(
                    language: language, client: .copilot,
                    report: state == .page ? nil : checkReport(state), in: self
                )
                defer { model.close() }
                assertPresentation(state, session: model.vault.onboarding.session(for: .copilot))
                let name = "0\(index + 1)-\(tag)-\(state.rawValue)"
                try renderer.render(model, as: name, scrollsToEnd: state != .page)
                names.append(name)
            }
        }
        XCTAssertEqual(try renderer.renderedFiles(), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 10)
    }

    /// The report the real check gives for each state, from a synthetic home.
    private func checkReport(_ state: State) throws -> AgentCheckReport {
        let home = root.appendingPathComponent("home-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let helper = home.appendingPathComponent("askkey")
        let hook = try CommandDiscoveryClient.copilot.configuration(
            home: home, helper: helper, backupDirectory: home.appendingPathComponent("backups")
        )
        if state == .connected || state == .hookEdited {
            let file = CommandDiscoveryClient.copilot.hooksURL(home: home)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var definition = try CommandDiscoveryClient.copilot.definition(helper: helper)
            if state == .hookEdited {
                var document = try XCTUnwrap(JSONSerialization.jsonObject(with: definition) as? [String: Any])
                document["synthetic"] = true
                definition = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
            }
            try definition.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let present = state != .confirm
        return try CommandHookOnboardingSetup.check(
            client: .copilot, hook: hook,
            plan: AgentOnboardingPlan(
                client: .copilot, createdAt: .distantPast, targetIdentity: "GitHub Copilot",
                scopeSummary: "", configurationPresent: false, verifiesOnly: false, preconditionSummary: ""
            ),
            verifyHelper: {},
            hasMCPConfiguration: {
                if state == .overridden { throw CopilotMCPError.overriddenEntry }
                return present
            },
            isMCPConnected: { present },
            previewMCP: {}
        )
    }

    private func assertPresentation(_ state: State, session: AgentClientOnboardingSession) {
        let presentation = AgentAccessPresentation(client: .copilot, session: session)
        switch state {
        case .page:
            XCTAssertEqual(presentation.status, .notConnected)
        case .confirm:
            XCTAssertEqual(session.attempt.phase, .readyToConfirm)
            XCTAssertEqual(presentation.notes.count, 1)
        case .connected:
            XCTAssertEqual(presentation.status, .connected)
            XCTAssertTrue(presentation.showsConnectedGuide)
            XCTAssertEqual(presentation.notes, [])
        case .overridden:
            XCTAssertEqual(session.attempt.failure, .entryOverridden)
            XCTAssertEqual(presentation.detail, AgentOnboardingCopy.message(
                for: .copilot, failure: .entryOverridden, change: .notWritten))
        case .hookEdited:
            XCTAssertEqual(session.attempt.failure, .customDiscoveryHook)
            XCTAssertTrue(presentation.headlineIsDiscoveryStatus)
            XCTAssertTrue(presentation.detail.contains("~/.copilot/hooks/askkey-discovery.json"), presentation.detail)
        }
    }
}
