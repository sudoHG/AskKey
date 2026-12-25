import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Join a Synced Library…** on a Mac whose own library is gone from iCloud. A has started over, and B joins it with a change
/// that nobody has decided.
extension SyncSettingsJoinTests {
    private func startWithoutTheLibrary() async throws -> SyncTestPage {
        try await startAsMembers()
        try a.mac.change("SYNTHETIC-A", to: "synthetic-a")
        try await until("A has sent it") { await self.a.isIdle }
        try b.mac.change("SYNTHETIC-A", to: "synthetic-b")
        try await until("nobody has decided") { try self.b.mac.vault.syncConflicts().count == 1 }
        try await until("B has said so") { await self.b.isIdle }
        server.deleteZone(Mac.libraryID)
        for services in [a!, b!] {
            services.devices.screenDidUnlockOrWake()
            try await until("\(services.mac.name) finds the library gone") { services.sync.goneBinding != nil }
        }
        try await XCTUnwrap(a.devices.syncStartOver).begin()
        try await until("A has sent everything") { await self.a.isIdle }
        let page = try SyncTestPage(b, decisions: .vault(b.mac.vault))
        pages.append(page)
        page.model.pageOpened(in: page.window)
        try await until("the page has read") { page.gone != nil }
        try await assertItIsUndecided(page)
        return page
    }

    /// The group still asks about the change.
    private func assertItIsUndecided(_ page: SyncTestPage, _ name: String = "", line: UInt = #line) async throws {
        await page.window.syncDecisions.refreshed()
        XCTAssertEqual(page.window.syncDecisions.decisions.conflicts.count, 1, name, line: line)
        XCTAssertTrue(page.rows.contains { if case .decisions = $0 { true } else { false } }, name, line: line)
    }

    /// B's sheet has taken the link of A's own flow, and both codes are there. Returns A's.
    private func exchange(_ page: SyncTestPage) async throws -> String {
        await a.enrollment.start()
        page.model.actions.joinLibrary?()
        XCTAssertEqual(page.join?.stage, .link(nil))
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing)) { link in
            page.model.joinActions.open(link)
            try await self.until("B has sent its request") { page.join?.stage == .pairing(.waitingForChallenge) }
        }
        return try await pairing.consent { try await self.a.enrollment.consent(allowRemote: true) }.formatted
    }

    private func startRow(_ page: SyncTestPage) -> Bool { page.rows.contains { if case .start(isEnabled: true, _) = $0 { true } else { false } } }

    // MARK: Before the confirmation

    /// Closing the sheet leaves everything as it was, with the library still gone.
    func testAJoinOverALibraryThatIsGoneIsClosedBeforeTheConfirmation() async throws {
        let page = try await startWithoutTheLibrary(), binding = try b.mac.vault.syncBinding()?.id
        for (step, closesPage) in [("the link", false), ("the codes", false), ("the codes", true)] {
            let name = "\(step), the page: \(closesPage)"
            if step == "the codes" { _ = try await exchange(page) } else { page.model.actions.joinLibrary?() }
            XCTAssertNotNil(page.join, name)
            if closesPage { page.model.pageClosed() } else { page.model.joinActions.cancel() }
            try await until("the pairing is over: \(name)") { page.join == nil && self.b.devices.syncPairing == nil }
            if closesPage { page.model.pageOpened(in: page.window) }
            await a.enrollment.cancel()
            await settle(b)
            XCTAssertEqual(page.gone?.first, "The synced library is gone from iCloud.", name)
            XCTAssertEqual(page.groupButton("Start Over…")?.isEnabled, true, name)
            XCTAssertNil(page.values.begun, name)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.id, binding, name)
            try await assertItIsUndecided(page, name)
        }
        XCTAssertEqual(b.script.authenticationReasons, [])
    }

    // MARK: After it

    /// The confirmation has ended the old binding, so a join that is given up leaves this Mac in no library. What nobody has
    /// decided is still in the group.
    func testAJoinOverALibraryThatIsGoneIsGivenUp() async throws {
        for isAdded in [false, true] {
            let page = try await startWithoutTheLibrary(), old = try b.mac.vault.syncBinding()?.id, name = "added: \(isAdded)"
            await page.model.enterMemberCode(try await exchange(page))
            try await hasConfirmed()
            page.model.joinActions.close()
            try await until("the group shows the wait: \(name)") { page.join(.waiting(.add)) }
            XCTAssertNil(page.gone, name)
            XCTAssertNotEqual(try b.mac.vault.syncBinding()?.id, old, name)
            if isAdded {
                await a.enrollment.pairing?.tick()
                try await passUntil(page, .planReady(addedBy: Self.nameOfA))
            }
            page.model.actions.cancelBegun()
            page.model.actions.cancelBegun()
            if isAdded {
                try await until("B has left: \(name)") { page.values.state == .ended(.left) && page.values.begun == nil }
            } else {
                try await until("it is as if it had never begun: \(name)") { page.join(.cancelled) }
            }
            XCTAssertNil(page.gone, name)
            XCTAssertTrue(startRow(page), name)
            try await assertItIsUndecided(page, name)
            XCTAssertEqual(b.script.authenticationReasons.count, 2, "one to join and one to cancel: \(name)")
            XCTAssertNil(page.window.errorMessage, name)
        }
    }

    /// The plan says how many of them the Merge ends.
    func testAJoinOverALibraryThatIsGoneToTheEnd() async throws {
        let page = try await startWithoutTheLibrary()
        await page.model.enterMemberCode(try await exchange(page))
        try await hasConfirmed()
        await a.enrollment.pairing?.tick()
        try await pass(5 * 60)
        try await until("the plan is there") { page.plan != nil }
        XCTAssertEqual(page.plan?.undecidedCount, 1)
        try await assertItIsUndecided(page)
        await page.merge()
        try await until("B is a member") { page.join?.stage == .joined && page.values.begun == nil }
        XCTAssertEqual(try b.mac.vault.syncBinding()?.libraryID, try a.mac.vault.syncBinding()?.libraryID)
        await page.window.syncDecisions.refreshed()
        XCTAssertEqual(page.window.syncDecisions.decisions.conflicts.count, 0)
        XCTAssertEqual(b.script.authenticationReasons.count, 2, "one to join and one to merge")
        XCTAssertNil(page.window.errorMessage)
    }
}
