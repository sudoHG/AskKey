import AppKit
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyAppKit

/// Renders the production Agent access route with the OpenCode row in a
/// hidden management window, in English and Simplified Chinese (#404): the
/// page, OpenCode not found, the confirmation, the connected guide with its
/// no-reminder line, an askkey entry turned off and an override from another
/// configuration. Each state comes from the real check with the adapter's
/// results stubbed. Set `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs;
/// they go to its `agent-access-opencode` folder.
@MainActor
final class AgentOnboardingOpenCodeRenderTests: AskKeyAppTestCase {
    private enum State: String, CaseIterable {
        case page, notFound = "not-found", confirm, connected, disabled, override
    }

    private var renderer: AgentAccessRenderer!
    private var root: URL!

    override func setUp() async throws {
        renderer = try AgentAccessRenderer(folder: "agent-access-opencode")
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("AskKeyOpenCodeRender-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        renderer.cleanUp()
    }

    func testOpenCodeRowInBothLanguagesThroughTheManagementWindow() throws {
        let previousLanguage = AppLanguage.current
        defer { AppLanguage.current = previousLanguage }
        var names: [String] = []
        for language in ["en", "zh-Hans"] {
            let tag = language == "en" ? "en" : "zh"
            for (index, state) in State.allCases.enumerated() {
                // The report is built in the language being rendered, as the App would.
                AppLanguage.current = language
                let model = try renderer.model(
                    language: language, client: .opencode,
                    report: state == .page ? nil : checkReport(state), in: self
                )
                defer { model.close() }
                assertPresentation(state, session: model.vault.onboarding.session(for: .opencode))
                let name = "0\(index + 1)-\(tag)-\(state.rawValue)"
                try renderer.render(model, as: name, scrollsToEnd: state != .page)
                names.append(name)
            }
        }
        XCTAssertEqual(try renderer.renderedFiles(), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 12)
    }

    /// The report the real check gives for each state; the adapter's plan
    /// and verification are stubbed.
    private func checkReport(_ state: State) throws -> AgentCheckReport {
        let home = root.appendingPathComponent("home", isDirectory: true)
        let connector = AgentClientConnector(home: home, supportDirectory: root.appendingPathComponent("support"),
                                             helperURL: root.appendingPathComponent("askkey"))
        let fileState: OpenCodeMCPPlan.State = switch state {
        case .confirm, .page, .notFound: .absent
        case .connected, .override: .matching
        case .disabled: .disabled
        }
        let plan = OpenCodeMCPPlan(
            version: OpenCodeMCPAdapter.minimumVersion, file: Self.displayedFile, state: fileState, fingerprint: nil
        )
        return try AgentClientConnector.checkOpenCode(
            plan: connector.localPlan(for: .opencode),
            read: {
                if state == .notFound { throw OpenCodeMCPError.notInstalled }
                return plan
            },
            isConnected: {
                // Another configuration resolves `askkey` differently.
                try AgentClientConnector.verified(connected: state != .override, reason: "client_override") {
                    OpenCodeMCPError.verificationFailed($0)
                }
            }
        )
    }

    /// Where the confirmation says the file goes; only shown, never read.
    private static let displayedFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/opencode/opencode.json")

    private func assertPresentation(_ state: State, session: AgentClientOnboardingSession) {
        let presentation = AgentAccessPresentation(client: .opencode, session: session)
        switch state {
        case .page:
            XCTAssertEqual(presentation.status, .notConnected)
        case .notFound:
            XCTAssertEqual(presentation.status, .notFound)
            XCTAssertEqual(presentation.detail, AgentOnboardingCopy.notFoundDetail(for: .opencode))
        case .confirm:
            XCTAssertEqual(session.attempt.phase, .readyToConfirm)
            XCTAssertNotNil(session.plan?.openCodeMCPPlan)
            XCTAssertEqual(presentation.headline, appLocalizedFormat("Ask Key will add itself to %@'s settings.", "OpenCode"))
            XCTAssertEqual(session.plan?.scopeSummary, appLocalizedFormat(
                "Create %@ with Ask Key's entry.", (Self.displayedFile.path as NSString).abbreviatingWithTildeInPath))
            XCTAssertEqual(presentation.notes, [])
        case .connected:
            XCTAssertEqual(presentation.status, .connected)
            XCTAssertTrue(presentation.showsConnectedGuide)
            XCTAssertEqual(AgentOnboardingCopy.reminderNote(for: .opencode).plainText,
                           AgentOnboardingCopy.discoveryStatus(.notOffered, for: .opencode))
        case .disabled:
            XCTAssertEqual(session.attempt.failure, .entryDisabled)
            XCTAssertEqual(presentation.detail, AgentOnboardingCopy.message(
                for: .opencode, failure: .entryDisabled, change: .notWritten))
        case .override:
            XCTAssertEqual(session.attempt.failure, .entryOverridden)
            XCTAssertEqual(presentation.detail, AgentOnboardingCopy.message(
                for: .opencode, failure: .entryOverridden, change: .notWritten))
        }
    }
}
