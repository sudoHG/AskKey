import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

/// Renders the production Agent access route in a hidden management window
/// for the per-client render tests (#399, #402). Set
/// `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs; they go to its
/// `folder` subfolder, otherwise to a temporary folder removed by `cleanUp()`.
@MainActor
struct AgentAccessRenderer {
    let directory: URL
    private let keepsRenders: Bool

    init(folder: String) throws {
        if let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent(folder, isDirectory: true)
            keepsRenders = true
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyAgentAccessRenders-\(UUID().uuidString)", isDirectory: true)
            keepsRenders = false
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func cleanUp() {
        if !keepsRenders { try? FileManager.default.removeItem(at: directory) }
    }

    /// The PNG files written so far.
    func renderedFiles() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") })
    }

    /// A management window model in `language` with one synthetic credential.
    /// When `report` is given, it runs through the coordinator's check for
    /// `client`, as the real check would deliver it.
    func model(
        language: String,
        client: AgentClient,
        report: AgentCheckReport?,
        in test: XCTestCase
    ) throws -> NoticeLayoutFixtures.Model {
        let model = try NoticeLayoutFixtures.Model(
            language: language, state: .management, recovery: false, broker: false,
            credentials: [Self.sampleCredential]
        )
        XCTAssertTrue(model.vault.reloadCredentials())
        model.vault.onboarding = AgentOnboardingCoordinator()
        guard let report else { return model }
        let coordinator = AgentOnboardingCoordinator(operations: .init(
            check: { _, _ in report },
            apply: { _, _, _ in XCTFail("Rendering must not apply settings"); throw AgentOnboardingFailure.cancelled },
            authenticate: { XCTFail("Rendering must not authenticate"); return .cancelled }
        ))
        model.vault.onboarding = coordinator
        let checked = test.expectation(description: "Check finished")
        Task { @MainActor in
            await coordinator.startCheck(client)
            checked.fulfill()
        }
        test.wait(for: [checked], timeout: 5)
        return model
    }

    func render(_ model: NoticeLayoutFixtures.Model, as name: String, scrollsToEnd: Bool, dark: Bool = false) throws {
        _ = NSApplication.shared
        model.vault.appearanceMode = dark ? "dark" : "light"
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
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = try XCTUnwrap(window.contentView)
        Self.settle(window)
        if scrollsToEnd {
            // The expanded row is near the end; show the end of the page.
            for scrollView in Self.scrollViews(in: view) {
                guard let document = scrollView.documentView else { continue }
                let overflow = document.frame.height - scrollView.contentView.bounds.height
                guard overflow > 0 else { continue }
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? overflow : 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            Self.settle(window)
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
            Self.settle(window, passes: 30, interval: 0.02)
            bitmap = try RemoteApprovalRenderTests.render(frame)
        }
        XCTAssertGreaterThan(Self.colorCount(bitmap), 8,
                             "\(name) drew nothing; hid \(hidden); \(Self.diagnostics(window))")
        if !hidden.isEmpty { print("\(name): hid \(hidden) before rendering") }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private static func settle(_ window: NSWindow, passes: Int = 8, interval: TimeInterval = 0.01) {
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
        id: "synthetic-agent-access-render", name: "Synthetic API", value: nil, usageInstructions: "",
        privateNotes: nil, groupName: nil, environmentVariable: nil, permission: .ask, expiresAt: nil,
        payloadKind: .bundle, originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
        components: [.init(name: "API_KEY", kind: .text, value: nil, delivery: .environmentVariable("SYNTHETIC_API_KEY"))]
    )
}
