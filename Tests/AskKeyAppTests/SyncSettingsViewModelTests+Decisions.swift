import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The buttons of the page for what sync leaves to the person (#511).
extension SyncSettingsViewModelTests {
    private typealias States = SyncScreenStates

    /// Three credentials that a lost Mac could read. The calls come from other threads.
    private final class Library: @unchecked Sendable {
        private let lock = NSLock()
        private var entries = ["A", "B", "C"].enumerated().map { States.entry($0.offset + 1, $0.element) }

        var calls: SyncDecisionCalls {
            var calls = SyncDecisionCalls.none
            calls.list = { [self] in SyncDecisions(exposures: [States.exposure(1, lock.withLock { entries })]) }
            calls.markRevoked = { [self] _, marked in lock.withLock { entries.removeAll { marked.contains($0) } } }
            return calls
        }
    }

    private func open(_ page: SyncTestPage) async throws {
        page.model.pageOpened(in: page.window)
        page.window.syncDecisions.refresh()
        try await until("the page has read") { page.values.state != .undetermined }
    }

    /// The next row moves to where the pointer is, and a mark can't be taken back.
    func testASecondClickOnMarkAsRevokedMarksNoOtherRow() async throws {
        let (a, _) = try await pair(.member), later = SyncGate()
        var calls = Library().calls
        calls.waitForSecondClick = { await later.pass() }
        let page = try SyncTestPage(a, decisions: calls)
        defer { page.model.pageClosed() }
        try await open(page)
        func rows() -> [SyncExposurePresentation.Row] { SyncExposurePresentation(page.values).departures.first?.rows ?? [] }
        func click() throws {
            let first = try XCTUnwrap(rows().first)
            page.model.actions.markRevoked(first.admission, first.entries)
        }
        try await until("the rows") { rows().map(\.title) == ["A", "B", "C"] }
        XCTAssertFalse(page.values.isMarkingRevoked)
        try click()
        await later.arrived()
        XCTAssertEqual(rows().map(\.title), ["B", "C"], "the rows are the new ones")
        XCTAssertTrue(page.values.isMarkingRevoked)
        try click()
        try await Task.sleep(for: .milliseconds(50))
        await page.window.syncDecisions.refreshed()
        XCTAssertEqual(rows().map(\.title), ["B", "C"])
        await later.open()
        try await until("the buttons work again") { !page.values.isMarkingRevoked }
        try click()
        try await until("the next one is marked") { rows().map(\.title) == ["C"] }
    }

    /// Marking a long list one by one may take longer than the session waits for a person.
    func testMarkAsRevokedAndIgnoreBeginTheTimeOfTheSessionAnew() async throws {
        let (a, _) = try await pair(.member)
        for marks in [true, false] {
            var calls = Library().calls
            calls.ignoreSetAside = { _ in }
            let page = try SyncTestPage(a, decisions: calls, idleLimit: 0.1)
            defer { page.model.pageClosed() }
            try await open(page)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(page.window.hasManagementSession, "no time runs yet")
            if marks { page.model.actions.markRevoked(States.digest(1), []) } else { page.model.actions.ignoreSetAside() }
            try await until("the session ends in its time, marks: \(marks)") { !page.window.hasManagementSession }
        }
    }

    /// Without the Vault's session nothing can be chosen, and unlocking the page opens both again.
    func testChooseLocksThePageOnceTheVaultsSessionHasEnded() async throws {
        let (a, _) = try await pair(.member)
        var calls = SyncDecisionCalls.none
        calls.fork = .init(read: { nil }, choose: { _, _ in }, keepSession: { a.devices.managementSessionIsOpen() })
        let page = try SyncTestPage(a, decisions: calls)
        defer { page.model.pageClosed() }
        try await open(page)
        a.mac.vault.endManagementSession()
        page.model.actions.chooseList()
        XCTAssertFalse(page.window.hasManagementSession)
        XCTAssertNil(page.window.syncDecisions.chooser.sheet)
    }
}
