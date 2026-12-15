import AppKit
import SwiftUI
import XCTest
import AskKeyTestSupport
@testable import AskKeyAppKit
@testable import AskKeyVault

/// The editor and both import flows keep the row tag of the version they
/// showed. A workspace reload replaces the credential they were given, never
/// that tag; an import's Replace falls back to Skip instead of moving to the
/// newer version (credential-sync spec → Permissions). Views are hosted without
/// a window and pressed through their registered actions; nothing is shown.
@MainActor
final class CredentialVersionBoundEditorTests: AskKeyAppTestCase {
    /// Import names follow the App language, so it is fixed before any credential is built.
    override func setUp() {
        super.setUp()
        AppLanguage.apply(mode: "en")
    }

    override func tearDown() {
        AppLanguage.apply(mode: "en")
        super.tearDown()
    }

    private static func credential(_ id: String = "synthetic-editor", name: String = "Synthetic",
                                   tag: UInt8) -> ManagedTextCredential {
        ManagedTextCredential(
            id: id, name: name, value: nil, usageInstructions: "", privateNotes: nil, groupName: nil,
            environmentVariable: nil, permission: .allowed, expiresAt: nil, payloadKind: .bundle,
            originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
            components: [.init(name: "API_KEY", kind: .text, value: nil, delivery: .environmentVariable("API_KEY"),
                               masked: true)],
            rowTag: CredentialRowTag(bytes: Data(repeating: tag, count: 33))
        )
    }

    // MARK: - Import Replace

    func testReplaceIsBoundToTheCredentialVersionThePreviewShowed() {
        let shown = Self.credential(tag: 1)
        let reloaded = Self.credential(tag: 2)
        let other = Self.credential("synthetic-other", tag: 1)
        var selection = FrozenImportConflictSelection()
        XCTAssertEqual(selection.choice(previewing: shown), .skip)

        selection.select(.replace, previewing: shown)
        XCTAssertEqual(selection.choice(previewing: shown), .replace)
        var unchanged = selection
        XCTAssertEqual(unchanged.decision(previewing: shown), .replace(.init(shown)))

        XCTAssertEqual(selection.choice(previewing: reloaded), .skip, "a newer version shows Skip at once")
        var racing = selection
        XCTAssertEqual(racing.decision(previewing: reloaded), .decideAgain, "Save never replaces the newer version")
        XCTAssertEqual(racing.choice(previewing: reloaded), .skip)
        selection.reconcile(previewing: reloaded)
        XCTAssertNil(selection.target)
        XCTAssertEqual(selection.decision(previewing: reloaded), .skip)

        selection.select(.replace, previewing: reloaded)
        XCTAssertEqual(selection.decision(previewing: reloaded), .replace(.init(reloaded)))
        selection.reconcile(previewing: other)
        XCTAssertEqual(selection.choice(previewing: other), .skip, "another credential took the name")
        selection.select(.replace, previewing: nil)
        XCTAssertEqual(selection.decision(previewing: nil), .skip)
    }

    func testAnInitialReplaceBindsToTheFirstVersionItPreviews() {
        let shown = Self.credential(tag: 1)
        var selection = FrozenImportConflictSelection(.replace)
        XCTAssertEqual(selection.choice(previewing: shown), .replace)
        selection.reconcile(previewing: shown)
        XCTAssertEqual(selection.target, .init(shown))
        XCTAssertEqual(selection.choice(previewing: Self.credential(tag: 2)), .skip)
    }

    // MARK: - Hosted views

    private final class Workspace {
        var credentials: [ManagedTextCredential]
        var metadataTags: [CredentialRowTag] = []
        var importTags: [CredentialRowTag] = []
        init(_ credentials: [ManagedTextCredential]) { self.credentials = credentials }
    }

    private func makeModel(_ workspace: Workspace) -> VaultViewModel {
        var mutations = CredentialWorkspaceMutations.readOnly { (workspace.credentials, [], [], false) }
        mutations.updateCredentialMetadata = { _, tag, _, _, _, _, _ in workspace.metadataTags.append(tag) }
        mutations.replaceImportedBundle = { _, tag, _, _ in workspace.importTags.append(tag) }
        let defaults = UserDefaults(suiteName: "CredentialVersionBoundEditor-\(UUID().uuidString)")!
        defaults.set("en", forKey: "languageMode")
        let model = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            accessRecords: .empty,
            eraseLocalLibrary: { _, _, _ in },
            unlockVault: {},
            beginManagementSession: { _ in },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            preferences: AppPreferences(defaults: defaults),
            loginItem: LoginItemController(isEnabled: { false }, setEnabled: { _ in }),
            agentAccessPolicyOperations: AgentAccessPolicyTestState().operations,
            credentialMutations: mutations
        )
        model.hasCompletedOnboarding = true
        model.hasManagementSession = true
        model.isLocked = false
        model.showsLockedWorkbench = false
        XCTAssertTrue(model.reloadCredentials())
        return model
    }

    private func host<V: View>(_ view: V, model: VaultViewModel, driver: OnboardingViewDriver) -> NSHostingView<AnyView> {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: AnyView(view
            .environment(model)
            .environment(\.viewActionRegistration, driver.registration)
            .frame(width: 980, height: 620)))
        hosting.frame = CGRect(x: 0, y: 0, width: 980, height: 620)
        pump(hosting)
        return hosting
    }

    private func pump(_ hosting: NSView, seconds: TimeInterval = 0.1) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        } while Date() < end
    }

    private func reload(_ workspace: Workspace, _ model: VaultViewModel, to credential: ManagedTextCredential,
                        in hosting: NSView) {
        workspace.credentials = [credential]
        XCTAssertTrue(model.reloadCredentials())
        pump(hosting)
    }

    func testTheEditorSavesWithTheTagItOpenedAfterTheWorkspaceReloads() {
        let opened = Self.credential(tag: 1)
        let workspace = Workspace([opened])
        let model = makeModel(workspace)
        var section = CredentialWorkspaceSection.all
        var route = CredentialWorkspaceRoute.editor(template: .custom, credentialID: opened.id)
        let driver = OnboardingViewDriver()
        let hosting = host(CredentialManagementView(
            selectedSection: Binding(get: { section }, set: { section = $0 }),
            route: Binding(get: { route }, set: { route = $0 })
        ), model: model, driver: driver)

        reload(workspace, model, to: Self.credential(tag: 2), in: hosting)
        XCTAssertTrue(driver.press(identifier: "credential-editor-save", in: hosting))
        pump(hosting)
        XCTAssertEqual(workspace.metadataTags, [opened.rowTag])
    }

    func testImportFromFileReplacesOnlyTheVersionItPreviewed() async throws {
        let existing = Self.credential(name: FrozenImportCopy.defaultName, tag: 1)
        let unchanged = Workspace([existing])
        let unchangedSkips = try await replaceFromFile(unchanged, reloadingTo: nil)
        XCTAssertEqual(unchangedSkips, 0)
        XCTAssertEqual(unchanged.importTags, [existing.rowTag], "Replace applies to the version previewed")

        let reloaded = Workspace([existing])
        let reloadedSkips = try await replaceFromFile(
            reloaded, reloadingTo: Self.credential(name: FrozenImportCopy.defaultName, tag: 2))
        XCTAssertEqual(reloadedSkips, 1)
        XCTAssertEqual(reloaded.importTags, [], "Replace fell back to Skip for the newer version")
    }

    /// Previews an import whose name matches the workspace's credential with
    /// Replace chosen, optionally reloads, confirms, and returns how many times
    /// the page finished without replacing.
    private func replaceFromFile(_ workspace: Workspace, reloadingTo newer: ManagedTextCredential?) async throws -> Int {
        let model = makeModel(workspace)
        var skipped = 0
        let driver = OnboardingViewDriver()
        let hosting = host(FrozenFileImportPage(group: nil, previewValues: [("API_KEY", "synthetic-new")],
                                                initialConflictChoice: .replace, onCancel: {},
                                                onSaved: { skipped += 1 }, onReplaced: { _ in }),
                           model: model, driver: driver)
        if let newer { reload(workspace, model, to: newer, in: hosting) }
        XCTAssertTrue(driver.press(identifier: "credential-import-confirm", in: hosting))
        // A replacement runs in a task after authentication; give it time to run.
        for _ in 0..<50 where workspace.importTags.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
            pump(hosting, seconds: 0.01)
        }
        return skipped
    }
}
