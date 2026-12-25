import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The management window shows what another Mac or an agent has changed, and takes nothing that is being typed (#511).
extension SyncConflictViewModelTests {
    /// What the window reads. Its calls come from other threads.
    private final class Workspace: @unchecked Sendable {
        private let lock = NSLock()
        private var storedNames: [String]
        private var storedLoads = 0
        private var storedOnLoad: (@Sendable () throws -> Void)?
        private var isOnMain = false

        init(_ names: [String]) { storedNames = names }

        var names: [String] {
            get { lock.withLock { storedNames } }
            set { lock.withLock { storedNames = newValue } }
        }
        var loads: Int { lock.withLock { storedLoads } }
        var lastLoadWasOnMain: Bool { lock.withLock { isOnMain } }
        func onLoad(_ body: (@Sendable () throws -> Void)?) { lock.withLock { storedOnLoad = body } }

        func load() throws -> [ManagedTextCredential] {
            let (names, body) = lock.withLock {
                storedLoads += 1
                isOnMain = Thread.isMainThread
                return (storedNames, storedOnLoad)
            }
            try body?()
            return names.map { SyncScreenStates.listed($0, name: $0) }
        }
    }

    private struct Unreadable: Error {}

    private func makeWindowModel(_ workspace: Workspace, decisions: SyncDecisionCalls = .none) -> VaultViewModel {
        SyncScreenStates.windowModel(decisions: decisions) { (try workspace.load(), []) }
    }

    // MARK: How often

    func testAWindowReloadsAtMostOnceInAWhile() async throws {
        var loads = 0
        let reload = SyncWorkspaceReload(interval: .milliseconds(150))
        reload.load = { isWelcome in if isWelcome() { loads += 1 } }
        let start = ContinuousClock.now
        for _ in 1...50 { reload.request() }
        try await wait("the first reload") { loads == 1 }
        for _ in 1...50 { reload.request() }
        try await Task.sleep(for: .milliseconds(20))
        if ContinuousClock.now - start < .milliseconds(150) { XCTAssertEqual(loads, 1) }
        try await wait("the second reload") { loads == 2 }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(150))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(loads, 2, "nothing asked for a third")
    }

    func testNothingReloadsWhileAnEditorIsOpen() async throws {
        var loads = 0
        let reload = SyncWorkspaceReload(interval: .milliseconds(1))
        reload.load = { isWelcome in if isWelcome() { loads += 1 } }
        reload.isHeld = true
        reload.request()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(loads, 0)
        reload.isHeld = false
        try await wait("the reload") { loads == 1 }
        // An editor that opens while a reload runs gets nothing of it either, and what was read is asked for again.
        var asked = 0
        reload.load = { isWelcome in
            asked += 1
            if asked == 1 { reload.isHeld = true }
            if isWelcome() { loads += 1 }
        }
        reload.request()
        try await wait("the read") { asked == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual([asked, loads], [1, 1])
        reload.isHeld = false
        try await wait("the reload") { loads == 2 }
        // Closing an editor under which nothing has changed reads nothing.
        reload.isHeld = true
        reload.isHeld = false
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(asked, 2)
    }

    // MARK: What a reload does

    func testAReloadShowsTheChangeAndSaysNothingIfItFails() async throws {
        let workspace = Workspace(["a"])
        let model = makeWindowModel(workspace)
        XCTAssertTrue(model.reloadCredentials())
        workspace.names = ["a", "b"]
        await model.reloadChangedCredentials(ifStill: { true })
        XCTAssertEqual(model.credentials.map(\.name), ["a", "b"])
        XCTAssertFalse(workspace.lastLoadWasOnMain)
        workspace.names = ["c"]
        await model.reloadChangedCredentials(ifStill: { false })
        XCTAssertEqual(model.credentials.map(\.name), ["a", "b"], "an editor has opened")
        workspace.onLoad { throw Unreadable() }
        await model.reloadChangedCredentials(ifStill: { true })
        XCTAssertEqual(model.credentials.map(\.name), ["a", "b"])
        XCTAssertNil(model.errorMessage)
    }

    func testAReloadThatReturnsLateIsDropped() async throws {
        let workspace = Workspace(["a"]), model = makeWindowModel(workspace)
        XCTAssertTrue(model.reloadCredentials())
        for overtake in [{ _ = model.reloadCredentials() }, { model.endManagementSession() }] {
            let gate = DispatchSemaphore(value: 0)
            workspace.names = ["old"]
            workspace.onLoad { gate.wait() }
            let before = workspace.loads
            let reload = Task { await model.reloadChangedCredentials(ifStill: { true }) }
            try await wait("the read") { workspace.loads == before + 1 }
            workspace.onLoad(nil)
            workspace.names = ["new"]
            overtake()
            let shown = model.credentials.map(\.name)
            gate.signal()
            await reload.value
            XCTAssertEqual(model.credentials.map(\.name), shown)
            XCTAssertFalse(shown.contains("old"))
        }
        XCTAssertEqual(model.credentials, [], "the session has ended")
    }

    // MARK: The window

    private func openWindow(_ model: VaultViewModel, _ route: Route) -> NSWindow {
        struct Page: View {
            @Bindable var route: Route
            @State private var section = CredentialWorkspaceSection.all
            var body: some View { CredentialManagementView(selectedSection: $section, route: $route.route) }
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620), styleMask: .borderless, backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Page(route: route).environment(model))
        window.layoutIfNeeded()
        return window
    }

    @Observable fileprivate final class Route {
        var route: CredentialWorkspaceRoute
        init(_ route: CredentialWorkspaceRoute) { self.route = route }
    }

    /// Lets the window draw and its tasks run.
    private func turn(_ window: NSWindow, _ milliseconds: Int = 60) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.layoutIfNeeded()
    }

    func testAChangeFromAnotherMacReachesTheWindowOnceAndStartsNoNextReload() async throws {
        let workspace = Workspace(["a"]), library = Library()
        library.decisions = SyncDecisions(conflicts: [SyncScreenStates.conflict(1)])
        let model = makeWindowModel(workspace, decisions: library.asCalls)
        let window = openWindow(model, Route(.library))
        defer { window.close() }
        try await turn(window)
        try await wait("the decisions") { model.syncDecisions.decisions.rows().count == 1 }
        let (loads, reads) = (workspace.loads, library.count("list"))
        // The Vault says that something changed from a thread of its own, and purging what is over 30 days old says it again.
        let purge = NSLock()
        workspace.onLoad {
            if purge.try() { NotificationCenter.default.post(name: .askKeyCredentialSnapshotDidChange, object: nil) }
        }
        workspace.names = ["a", "b"]
        library.decisions = SyncDecisions()
        await Task.detached { NotificationCenter.default.post(name: .askKeyCredentialSnapshotDidChange, object: nil) }.value
        try await wait("the change") { model.credentials.count == 2 }
        try await wait("the decisions") { model.syncDecisions.decisions.rows().isEmpty }
        try await Task.sleep(for: .milliseconds(2_300))
        XCTAssertEqual(workspace.loads - loads, 2, "the purge's own change, and no more")
        XCTAssertLessThanOrEqual(library.count("list") - reads, 2)
    }

    func testAnEditorKeepsWhatWasTypedWhileItsCredentialIsDeletedElsewhere() async throws {
        let workspace = Workspace(["Deploy Key"]), model = makeWindowModel(workspace)
        XCTAssertTrue(model.reloadCredentials())
        let route = Route(.editor(template: .custom, credentialID: "Deploy Key"))
        let window = openWindow(model, route)
        defer { window.close() }
        try await turn(window)
        func fields(_ text: String) -> [NSTextField] {
            var open = [window.contentView!], found: [NSTextField] = []
            while let view = open.popLast() {
                if let field = view as? NSTextField, field.stringValue == text { found.append(field) }
                open += view.subviews
            }
            return found
        }
        let field = try XCTUnwrap(fields("Deploy Key").first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("Synthetic new name", replacementRange: editor.selectedRange())
        try await turn(window)
        let loads = workspace.loads
        workspace.names = []
        NotificationCenter.default.post(name: .askKeyCredentialSnapshotDidChange, object: nil)
        try await turn(window, 300)
        XCTAssertEqual(workspace.loads, loads)
        XCTAssertEqual(model.credentials.count, 1)
        XCTAssertEqual(fields("Synthetic new name").count, 1, "what was typed is still there")
        // Once it closes, the list is the one that the other Mac left.
        route.route = .library
        try await turn(window)
        try await wait("the reload") { model.credentials.isEmpty }
    }

    func testTheEndOfTheSessionClosesTheSheet() async throws {
        let library = Library(), workspace = Workspace(["a"])
        library.decisions = SyncDecisions(conflicts: [SyncScreenStates.conflict(1)])
        library.sides = [SyncScreenStates.token(1): SyncScreenStates.values]
        let model = makeWindowModel(workspace, decisions: library.asCalls)
        model.syncDecisions.refresh()
        try await wait("the rows") { !model.syncDecisions.decisions.rows().isEmpty }
        model.syncDecisions.open(model.syncDecisions.decisions.rows()[0])
        try await wait("the sheet") { model.syncDecisions.sheet?.work == nil }
        model.syncDecisions.reveal()
        try await wait("the reveal") { model.syncDecisions.sheet?.revealed != nil }
        model.lock()
        XCTAssertNil(model.syncDecisions.sheet)
        XCTAssertEqual(model.syncDecisions.decisions, SyncDecisions())
        model.syncDecisions.refresh()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(model.syncDecisions.decisions, SyncDecisions(), "nothing is read without a session")
    }
}
