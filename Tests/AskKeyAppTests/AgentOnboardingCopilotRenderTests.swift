import AppKit
import SwiftUI
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyAppKit
@testable import AskKeyVault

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

    private var directory: URL!
    private var keepsRenders = false
    private var root: URL!

    override func setUp() async throws {
        if let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("agent-access-copilot", isDirectory: true)
            keepsRenders = true
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyCopilotRenders-\(UUID().uuidString)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("AskKeyCopilotRender-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        if !keepsRenders { try? FileManager.default.removeItem(at: directory) }
    }

    func testCopilotRowInBothLanguagesThroughTheManagementWindow() throws {
        let previousLanguage = AppLanguage.current
        defer { AppLanguage.current = previousLanguage }
        var names: [String] = []
        for language in ["en", "zh-Hans"] {
            let tag = language == "en" ? "en" : "zh"
            for (index, state) in State.allCases.enumerated() {
                let model = try NoticeLayoutFixtures.Model(
                    language: language, state: .management, recovery: false, broker: false,
                    credentials: [Self.sampleCredential]
                )
                defer { model.close() }
                XCTAssertTrue(model.vault.reloadCredentials())
                if state != .page {
                    let report = try checkReport(state)
                    let coordinator = AgentOnboardingCoordinator(operations: .init(
                        check: { _, _ in report },
                        apply: { _, _, _ in XCTFail("Rendering must not apply settings"); throw AgentOnboardingFailure.cancelled },
                        authenticate: { XCTFail("Rendering must not authenticate"); return .cancelled }
                    ))
                    model.vault.onboarding = coordinator
                    let checked = expectation(description: "Check finished")
                    Task { @MainActor in
                        await coordinator.startCheck(.copilot)
                        checked.fulfill()
                    }
                    wait(for: [checked], timeout: 5)
                }
                assertPresentation(state, session: model.vault.onboarding.session(for: .copilot))
                let name = "0\(index + 1)-\(tag)-\(state.rawValue)"
                try render(model, as: name, scrollsToEnd: state != .page)
                names.append(name)
            }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(Set(files), Set(names.map { $0 + ".png" }))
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
            XCTAssertEqual(presentation.status, .notChecked)
        case .confirm:
            XCTAssertEqual(session.attempt.phase, .readyToConfirm)
            XCTAssertEqual(presentation.notes.count, 1)
        case .connected:
            XCTAssertEqual(presentation.status, .connected)
            XCTAssertTrue(presentation.showsConnectedGuide)
            XCTAssertEqual(presentation.notes.count, 2)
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

    private func render(_ model: NoticeLayoutFixtures.Model, as name: String, scrollsToEnd: Bool) throws {
        _ = NSApplication.shared
        let navigation = ManagementNavigation()
        navigation.section = .agentAccess
        navigation.route = .agentAccess
        let window = ManagementWindowConfiguration.makeWindow(
            rootView: SettingsView(navigation: navigation)
                .environment(model.vault)
                .environment(\.locale, model.vault.appLocale)
        )
        defer { window.close() }
        ManagementWindowConfiguration.apply(to: window)
        window.appearance = NSAppearance(named: .aqua)
        let view = try XCTUnwrap(window.contentView)
        settle(window)
        if scrollsToEnd {
            // The expanded row is the last one; show the end of the page.
            for scrollView in Self.scrollViews(in: view) {
                guard let document = scrollView.documentView else { continue }
                let overflow = document.frame.height - scrollView.contentView.bounds.height
                guard overflow > 0 else { continue }
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? overflow : 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            settle(window)
        }
        XCTAssertFalse(window.isVisible)
        let frame = try XCTUnwrap(view.superview)
        var bitmap = try RemoteApprovalRenderTests.render(frame)
        var hidden: [String] = []
        if Self.colorCount(bitmap) <= 8 {
            // A page whose scroll view reaches under the title bar gets the
            // system's scroll edge effect, which an offscreen capture may
            // not draw; hide it. A slower runner can also need a display pass.
            for effect in Self.allViews(in: view) where Self.isEdgeEffect(effect) {
                hidden.append("\(type(of: effect))")
                effect.isHidden = true
            }
            window.display()
            CATransaction.flush()
            settle(window, passes: 30, interval: 0.02)
            bitmap = try RemoteApprovalRenderTests.render(frame)
        }
        XCTAssertGreaterThan(Self.colorCount(bitmap), 8,
                             "\(name) drew nothing; hid \(hidden); \(Self.diagnostics(window))")
        if !hidden.isEmpty { print("\(name): hid \(hidden) before rendering") }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private func settle(_ window: NSWindow, passes: Int = 8, interval: TimeInterval = 0.01) {
        for _ in 0..<passes {
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: interval))
        }
    }

    /// Distinct colors right of the sidebar; an offscreen window that drew
    /// nothing there has a few.
    private static func colorCount(_ bitmap: NSBitmapImageRep) -> Int {
        var colors = Set<String>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 12) {
            for x in stride(from: Int(WorkspaceVisualContract.sidebarWidth * 2), to: bitmap.pixelsWide, by: 12) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                colors.insert(String(format: "%.2f %.2f %.2f", color.redComponent, color.greenComponent, color.blueComponent))
            }
        }
        return colors.count
    }

    /// What the window holds right of the sidebar, for a render that drew nothing.
    private static func diagnostics(_ window: NSWindow) -> String {
        guard let root = window.contentView else { return "no content view" }
        var lines = ["scale \(window.backingScaleFactor) layer \(root.wantsLayer)"]
        var pending: [(NSView, Int)] = [(root, 0)]
        while let (view, depth) = pending.popLast(), lines.count < 60 {
            let frame = view.convert(view.bounds, to: nil)
            if frame.maxX > WorkspaceVisualContract.sidebarWidth {
                var line = "\(depth) \(type(of: view)) \(frame.integral) hidden \(view.isHidden) alpha \(view.alphaValue)"
                if let scroll = view as? NSScrollView {
                    line += " doc \(scroll.documentView.map { "\($0.frame.integral) flipped \($0.isFlipped)" } ?? "nil")"
                    line += " clip \(scroll.contentView.bounds.integral)"
                }
                lines.append(line)
            }
            pending.append(contentsOf: view.subviews.reversed().map { ($0, depth + 1) })
        }
        return lines.joined(separator: "; ")
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    private static func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(allViews)
    }

    private static func isEdgeEffect(_ view: NSView) -> Bool {
        let name = String(describing: type(of: view))
        return ["Pocket", "EdgeEffect", "Backdrop"].contains { name.contains($0) }
    }

    private static let sampleCredential = ManagedTextCredential(
        id: "synthetic-copilot-render", name: "Synthetic API", value: nil, usageInstructions: "",
        privateNotes: nil, groupName: nil, environmentVariable: nil, permission: .ask, expiresAt: nil,
        payloadKind: .bundle, originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
        components: [.init(name: "API_KEY", kind: .text, value: nil, delivery: .environmentVariable("SYNTHETIC_API_KEY"))]
    )
}
