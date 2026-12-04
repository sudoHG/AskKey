import AppKit
import SwiftUI
import XCTest
import AskKeyBroker
@testable import AskKeyAppKit
@testable import AskKeyVault

/// Replacing an existing credential's items from an import, in English and
/// Simplified Chinese, as 2x PNGs of each page at the management window's
/// content width, made as tall as the page so nothing has to scroll: the
/// new-credential editor in the name-collision state, the editor with
/// Replace chosen, Import from File with Replace chosen, and an `.env`
/// chosen while editing the credential. The existing credential is Allow
/// with an expiry, keeps `ROOT_PASSWORD` in the App and has `OLD_SECRET`,
/// which the import lacks; the import adds `NEW_TOKEN`. Nothing is ordered
/// in. Set `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs; they go to
/// its `import-replacement` folder.
@MainActor
final class ImportReplacementRenderTests: AskKeyAppTestCase {
    private static let expiry = Date(timeIntervalSince1970: 1_801_353_600) // 2027-01-31 UTC
    private static let pairs: [(name: String, value: String)] = [
        ("API_KEY", "synthetic-api-key"),
        ("ROOT_PASSWORD", "synthetic-root-password"),
        ("NEW_TOKEN", "synthetic-new-token"),
    ]
    private static let imported = pairs.map { CredentialComponentInput(name: $0.name, value: .text($0.value)) }
    private static let expectedChanges: [CredentialImportReplacement.Change] = [
        .init(name: "NEW_TOKEN", delivery: .environmentVariable("NEW_TOKEN"), kind: .added),
        .init(name: "OLD_SECRET", delivery: .environmentVariable("OLD_SECRET"), kind: .removed),
    ]

    private var directory: URL!
    private var keepsRenders = false

    override func setUp() async throws {
        if let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("import-replacement", isDirectory: true)
            keepsRenders = true
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyImportReplacementRenders-\(UUID().uuidString)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
    }

    override func tearDown() async throws {
        if !keepsRenders { try? FileManager.default.removeItem(at: directory) }
    }

    /// The stored credential; `revealed` adds what an authenticated edit loads.
    private static func existing(permission: CredentialPermission = .allowed, expiresAt: Date? = expiry,
                                 revealed: Bool = false) -> ManagedTextCredential {
        func value(_ name: String) -> CredentialComponentValue? { revealed ? .text("synthetic-old-\(name)") : nil }
        return ManagedTextCredential(
            id: "synthetic-import-replacement", name: FrozenImportCopy.defaultName, value: nil,
            usageInstructions: "Synthetic release fixture", privateNotes: revealed ? "" : nil, groupName: nil,
            environmentVariable: nil, permission: permission, expiresAt: expiresAt, payloadKind: .bundle,
            originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
            components: [
                .init(name: "API_KEY", value: value("API_KEY"), delivery: .environmentVariable("API_KEY")),
                .init(name: "ROOT_PASSWORD", value: value("ROOT_PASSWORD"), delivery: .none, masked: !revealed),
                .init(name: "OLD_SECRET", value: value("OLD_SECRET"), delivery: .environmentVariable("OLD_SECRET")),
            ]
        )
    }

    func testReplacementShowsWhatTakesEffectAndListsEveryDifference() {
        let presentation = FrozenImportReplacementPresentation(existing: Self.existing(), imported: Self.imported)
        XCTAssertEqual(presentation.permission, .allowed)
        XCTAssertEqual(presentation.expiryText, "2027-01-31")
        XCTAssertEqual(presentation.changes, Self.expectedChanges)
        XCTAssertTrue(presentation.callsOutAllow)

        let askPresentation = FrozenImportReplacementPresentation(
            existing: Self.existing(permission: .ask, expiresAt: nil), imported: Self.imported)
        XCTAssertNil(askPresentation.expiryText)
        XCTAssertFalse(askPresentation.callsOutAllow, "Only Allow hands new items to agents without asking")
        let keptOnly = FrozenImportReplacementPresentation(existing: Self.existing(), imported: Array(Self.imported.prefix(2)))
        XCTAssertEqual(keptOnly.changes, [Self.expectedChanges[1]], "Items that keep their delivery are not listed")
        XCTAssertFalse(keptOnly.callsOutAllow)
        XCTAssertEqual(FrozenImportReplacementPresentation(existing: Self.existing(), imported: nil).changes, [],
                       "Incomplete items list nothing rather than every item as removed")

        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        AppLanguage.current = "zh-Hans"
        XCTAssertEqual(FrozenImportReplacementPresentation.keepsHelp,
                       "替换时保留现有的权限、到期时间和交付方式，可在凭证页修改。") // i18n-literal: Expected Simplified Chinese catalog value.
        XCTAssertEqual(FrozenImportReplacementPresentation.allowWarning,
                       "Agent 无需询问就能使用新增内容。") // i18n-literal: Expected Simplified Chinese catalog value.
        XCTAssertEqual(FrozenImportReplacementPresentation.line(for: presentation.changes[0]).plainText,
                       "NEW_TOKEN · 使用时作为环境变量 NEW_TOKEN 交给程序") // i18n-literal: Expected Simplified Chinese catalog value.
        XCTAssertEqual(FrozenImportReplacementPresentation.line(for: presentation.changes[1]).plainText, "OLD_SECRET")
        XCTAssertEqual(FrozenImportReplacementPresentation.tag(for: presentation.changes[1]).title, "移除") // i18n-literal: Expected Simplified Chinese catalog value.
    }

    /// Choosing an `.env` while editing keeps each item's delivery and masking,
    /// and the editor lists what saving changes.
    func testEditingImportKeepsDeliveryAndMaskingByName() throws {
        let loaded = try CredentialEditorComponentLoader.load(Self.existing(revealed: true).components)
        let drafts = CredentialEditorView.importedDrafts(Self.pairs, keeping: loaded)
        let inputs = try XCTUnwrap(CredentialEditorComponentValidation.inputs(drafts))
        XCTAssertEqual(inputs.map(\.name), ["API_KEY", "ROOT_PASSWORD", "NEW_TOKEN"])
        XCTAssertEqual(inputs.map(\.delivery), [.environmentVariable("API_KEY"), .none, .environmentVariable("NEW_TOKEN")])
        XCTAssertEqual(inputs.map(\.masked), [true, false, true])
        XCTAssertEqual(inputs.map(\.value), Self.imported.map(\.value))
        XCTAssertEqual(CredentialImportReplacement.difference(inputs, from: Self.existing().components), Self.expectedChanges)
        let fresh = try XCTUnwrap(CredentialEditorComponentValidation.inputs(CredentialEditorView.importedDrafts(Self.pairs)))
        XCTAssertEqual(fresh[1].delivery, .environmentVariable("ROOT_PASSWORD"), "A new credential has nothing to keep")
    }

    func testCollisionAndReplacementRenderInBothLanguages() throws {
        var names: [String] = []
        try ApprovalCardFixtures.withLanguages { language in
            let tag = language == "en" ? "en" : "zh"
            let fixture = try NoticeLayoutFixtures.Model(language: language, state: .management, recovery: false,
                                                         broker: false, credentials: [Self.existing()],
                                                         revealing: Self.existing(revealed: true))
            defer { fixture.close() }
            XCTAssertTrue(fixture.vault.reloadCredentials())
            let pages: [(String, FrozenImportConflictChoice, Bool)] = [
                ("01-\(tag)-editor-collision", .skip, true),
                ("02-\(tag)-editor-replace-new-deliverable", .replace, true),
                ("03-\(tag)-import-replace-new-deliverable", .replace, false),
            ]
            for (name, choice, editor) in pages {
                let page = editor
                    ? AnyView(CredentialEditorView(credential: nil, initialImport: Self.pairs, initialConflictChoice: choice))
                    : AnyView(FrozenFileImportPage(group: nil, previewValues: Self.pairs, initialConflictChoice: choice,
                                                   onCancel: {}, onSaved: {}))
                try render(page, vault: fixture.vault, as: name)
                names.append(name)
            }
            // Editing loads the contents after authentication, then applies the import.
            let editing = "04-\(tag)-editor-edit-env-import"
            let credential = try XCTUnwrap(fixture.vault.credentials.first)
            try render(AnyView(CredentialEditorView(credential: credential, initialImport: Self.pairs)),
                       vault: fixture.vault, as: editing, readOnlyPolicy: false,
                       ready: { fixture.vault.revealedCredential != nil })
            names.append(editing)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(Set(files), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 8)
    }

    // MARK: Rendering

    private func render(_ page: AnyView, vault: VaultViewModel, as name: String,
                        readOnlyPolicy: Bool = true, ready: () -> Bool = { true }) throws {
        let width = WorkspaceVisualContract.windowWidth - WorkspaceVisualContract.sidebarWidth
        let hosting = NSHostingView(rootView: page
            .environment(vault)
            .environment(\.locale, vault.appLocale)
            .preferredColorScheme(.light))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer { window.close() }
        settle(window)
        for _ in 0..<200 where !ready() {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(ready(), "\(name) never became ready")
        settle(window)
        let scroll = try largestScrollView(in: hosting)
        let document = try XCTUnwrap(scroll.documentView)
        let height = ceil(600 - scroll.frame.height + document.frame.height)
        window.setContentSize(NSSize(width: width, height: height))
        settle(window)
        XCTAssertFalse(window.isVisible)
        if readOnlyPolicy { try assertReadOnlyPolicy(in: hosting, name: name) }
        try export(hosting, as: name)
    }

    /// The permission control shows Allow and the expiry shows its date, both disabled.
    private func assertReadOnlyPolicy(in root: NSView, name: String) throws {
        let views = allViews(in: root)
        let permission = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first, name)
        XCTAssertFalse(permission.isEnabled, name)
        XCTAssertEqual(permission.label(forSegment: permission.selectedSegment), CredentialPermission.allowed.editorTitle, name)
        let expiry = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "2027-01-31" }, name)
        XCTAssertFalse(expiry.isEnabled, name)
    }

    private func allViews(in root: NSView) -> [NSView] {
        var pending = [root]
        var found: [NSView] = []
        while let view = pending.popLast() {
            found.append(view)
            pending.append(contentsOf: view.subviews)
        }
        return found
    }

    private func largestScrollView(in root: NSView) throws -> NSScrollView {
        try XCTUnwrap(allViews(in: root).compactMap { $0 as? NSScrollView }.max { $0.bounds.height < $1.bounds.height })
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
