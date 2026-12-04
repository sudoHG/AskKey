import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit

/// Renders the copy #377 adds, in English and Simplified Chinese, as 2x
/// PNGs: the notification a launch kept in the menu bar posts for each
/// problem, drawn as a banner from the request's own title and body (the
/// system draws the real one), and the whole Settings page at the
/// management window's content width, ending with the **Erase Local Data**
/// explanation, then the real management window showing an erase request
/// Ask Key could not verify and an erase that did not finish. Nothing is
/// ordered in or scrolled. Set
/// `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs; they go to its
/// `launch-and-erase` folder.
@MainActor
final class LaunchNotificationAndEraseRenderTests: AskKeyAppTestCase {
    private var directory: URL!
    private var keepsRenders = false
    private var previousIcon: NSImage?

    override func setUp() async throws {
        if let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("launch-and-erase", isDirectory: true)
            keepsRenders = true
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyLaunchAndEraseRenders-\(UUID().uuidString)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        previousIcon = NSApp.applicationIconImage
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        NSApp.applicationIconImage = NSImage(contentsOf: root.appendingPathComponent("assets/AppIcon.icon/Assets/AppIcon.png"))
    }

    override func tearDown() async throws {
        NSApp.applicationIconImage = previousIcon
        if !keepsRenders { try? FileManager.default.removeItem(at: directory) }
    }

    func testLaunchNotificationsAndEraseTextRenderInBothLanguages() throws {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        let erase = "Permanently deletes all credentials, groups, records and this Mac's device identity; paired iPhones must pair again. This cannot be undone."
        let eraseChinese = "永久删除全部凭证、分组、记录和这台 Mac 的设备身份，无法恢复；已配对的 iPhone 需要重新配对。" // i18n-literal: Expected Simplified Chinese catalog value.
        XCTAssertEqual(AppLanguage.localized(erase, language: "zh-Hans"), eraseChinese)
        for key in ["Ask Key Can't Verify an Erase Request", "Agent access stays off until you choose.", "Keep Library",
                    "The Erase Didn't Finish", "Agent access stays off until the erase finishes."] {
            XCTAssertNotEqual(AppLanguage.localized(key, language: "zh-Hans"), key, "untranslated: \(key)")
        }
        var names: [String] = []
        for language in ["en", "zh-Hans"] {
            AppLanguage.current = language
            let tag = language == "en" ? "en" : "zh"
            let problems: [(LaunchProblemReminder, String)] = [
                (.agentAccessNotStarted, "agent-access-not-started"),
                (.keychainConflict, "keychain-conflict"),
                (.agentAccessNeedsResume, "agent-access-needs-resume"),
            ]
            for (index, (problem, label)) in problems.enumerated() {
                let content = problem.request.content
                let name = "0\(index + 1)-\(tag)-notification-\(label)"
                try renderBanner(NotificationBanner(title: content.title, message: content.body), as: name)
                names.append(name)
            }
            let name = "04-\(tag)-settings-erase-local-data"
            try renderSettings(language: language, as: name)
            names.append(name)
            let review = "05-\(tag)-window-unverified-erase"
            try renderEraseReviewWindow(.unverified, language: language, as: review)
            names.append(review)
            let unfinished = "06-\(tag)-window-unfinished-erase"
            try renderEraseReviewWindow(.unfinished, language: language, as: unfinished)
            names.append(unfinished)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(Set(files), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 12)
    }

    // MARK: Rendering

    private func renderBanner(_ banner: NotificationBanner, as name: String) throws {
        let hosting = NSHostingView(rootView: banner)
        hosting.appearance = NSAppearance(named: .aqua)
        hosting.frame = CGRect(origin: .zero, size: hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.bounds.height, 60, name)
        try export(hosting, as: name)
    }

    /// The Settings page as the management window's content column shows
    /// it, made as tall as its content so nothing has to scroll.
    private func renderSettings(language: String, as name: String) throws {
        let fixture = try NoticeLayoutFixtures.Model(language: language, state: .management, recovery: false, broker: false)
        defer { fixture.close() }
        let width = WorkspaceVisualContract.windowWidth - WorkspaceVisualContract.sidebarWidth
        let hosting = NSHostingView(rootView: FrozenSettingsPage()
            .environment(fixture.vault)
            .environment(\.locale, fixture.vault.appLocale)
            .preferredColorScheme(.light))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer { window.close() }
        settle(window)
        let document = try XCTUnwrap(largestScrollView(in: hosting).documentView)
        let height = ceil(document.frame.height)
        XCTAssertGreaterThan(height, 600, "\(name): the page is taller than the first frame")
        window.setContentSize(NSSize(width: width, height: height))
        settle(window)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(hosting.bounds.height, height, name)
        try export(hosting, as: name)
    }

    /// The real management window, built as `ensureManagementWindow` builds
    /// it, while an erase journal waits for the owner: the review replaces
    /// the locked page and the sidebar stays. An unverified journal asks for
    /// the typed confirmation as Settings' erase does; an unfinished erase
    /// offers only continuing it.
    private func renderEraseReviewWindow(_ mode: LocalEraseReviewMode, language: String, as name: String) throws {
        let fixture = try NoticeLayoutFixtures.Model(language: language, state: .locked, recovery: false, broker: false)
        defer { fixture.close() }
        fixture.vault.localEraseReviewMode = mode
        XCTAssertEqual(fixture.vault.settingsEntryState, .eraseReview)
        let window = ManagementWindowConfiguration.makeWindow(rootView: SettingsView()
            .environment(fixture.vault)
            .environment(\.locale, fixture.vault.appLocale))
        defer { window.close() }
        ManagementWindowConfiguration.apply(to: window)
        window.appearance = NSAppearance(named: .aqua)
        settle(window)
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(fixture.vault.errorMessage, "\(name): the review is a page, not an alert")
        try export(try XCTUnwrap(window.contentView?.superview), as: name)
    }

    private func largestScrollView(in root: NSView) throws -> NSScrollView {
        var pending = [root]
        var found: [NSScrollView] = []
        while let view = pending.popLast() {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            pending.append(contentsOf: view.subviews)
        }
        return try XCTUnwrap(found.max { $0.bounds.height < $1.bounds.height })
    }

    private func settle(_ window: NSWindow) {
        let view = window.contentView!
        for _ in 0..<8 {
            window.layoutIfNeeded()
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }

    /// Writes the PNG and fails when it is nearly a single color, as a view
    /// that drew nothing would be.
    private func export(_ view: NSView, as name: String) throws {
        let bitmap = try RemoteApprovalRenderTests.render(view)
        var colors = Set<String>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 12) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 12) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                colors.insert(String(format: "%.2f %.2f %.2f", color.redComponent, color.greenComponent, color.blueComponent))
            }
        }
        XCTAssertGreaterThan(colors.count, 8, "\(name) drew nothing")
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5_000, "\(name) did not render")
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
}

/// A notification banner drawn from a request's title and body, at the
/// width macOS shows one, on a plain desktop color.
private struct NotificationBanner: View {
    let title: String
    let message: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(message).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Color.black.opacity(0.85))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 344, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(white: 0.97)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.black.opacity(0.1)))
        .padding(24)
        .background(Color(red: 0.55, green: 0.64, blue: 0.76))
    }
}
