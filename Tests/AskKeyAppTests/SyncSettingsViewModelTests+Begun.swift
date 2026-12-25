import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// An Add that has not ended, as the group shows it.
extension SyncSettingsViewModelTests {
    func testAnAddGoesOnFromTheGroup() async throws {
        let (a, b, result) = try await stopped(stops[4], .member)
        let page = try await open(a)
        XCTAssertNil(page.add, "nobody opened it")
        XCTAssertEqual(page.values.begun, SyncBegun(step: .adding(mac: "B"), stop: .iCloud))
        try await relaunch(a)
        let later = try await open(a)
        try await until("the person has to go on") { later.values.begun == SyncBegun(step: .adding(mac: "B")) }

        // The person cancels at the prompt, which says nothing. The sheet closes, and the group still offers it.
        a.letGo()
        a.script.authenticationResults = [.cancelled]
        await later.model.continueAdd()
        XCTAssertNil(later.add)
        XCTAssertNil(later.window.errorMessage)
        XCTAssertEqual(later.values.begun, SyncBegun(step: .adding(mac: "B")))
        a.script.duringAuthentication = { XCTAssertEqual(later.add?.stage, .adding(mac: "B", upload: nil)) }
        await later.model.continueAdd()
        try await until("it is added") { later.add?.stage == .added(mac: "B") }
        XCTAssertNil(later.values.begun)
        try await assertItIsAdded(a, b, result)
        later.model.closeSheet()
    }

    /// **Continue** goes on without its sheet, and another one shows it again.
    func testContinueRunsOnce() async throws {
        let (a, _, _) = try await stopped(stops[4], .member)
        try await relaunch(a)
        let page = try await open(a), adding = SyncAddValues.Stage.adding(mac: "B", upload: nil)
        try await until("the person has to go on") { page.values.begun == SyncBegun(step: .adding(mac: "B")) }
        await settle(a)
        a.letGo()
        let hold = a.hold(.fetch), prompts = a.prompts
        a.script.authenticationResults = [.cancelled]
        page.model.actions.continueAdd()
        await hold.reached()
        XCTAssertEqual(page.add?.stage, adding)
        page.model.addActions.close()
        XCTAssertNil(page.add)
        page.model.actions.continueAdd()
        try await until("it is shown again") { page.add?.stage == adding }
        await hold.release()
        try await until("the sheet has nothing more to show") { page.add == nil }
        await settle(a)
        XCTAssertEqual(a.prompts, prompts + 1)
        XCTAssertEqual(page.values.begun, SyncBegun(step: .adding(mac: "B")))
        await page.model.continueAdd()
        XCTAssertEqual(a.prompts, prompts + 2, "it has ended, so this is another one")
        page.model.closeSheet()
    }

    /// The vault's session can end before the window's. Then the page locks, instead of doing nothing.
    func testContinueWithoutASessionLocksThePage() async throws {
        let (a, _, _) = try await stopped(stops[4], .member)
        try await relaunch(a)
        let page = try await open(a), begun = SyncBegun(step: .adding(mac: "B"))
        try await until("the person has to go on") { page.values.begun == begun }
        a.letGo()
        a.mac.vault.endManagementSession()
        let prompts = a.prompts
        await page.model.continueAdd()
        XCTAssertFalse(page.window.hasManagementSession)
        XCTAssertNil(page.add)
        XCTAssertEqual(a.prompts, prompts)
        XCTAssertEqual(page.values.begun, begun)

        try a.mac.vault.beginManagementSession(using: .allow)
        page.window.hasManagementSession = true
        await page.model.continueAdd()
        try await until("it is added") { page.add?.stage == .added(mac: "B") }
        XCTAssertEqual(a.prompts, prompts + 1)
        page.model.closeSheet()
    }

    /// The sheet is closed, and the Add ends without it. Nothing more is said.
    func testAnAddThatEndsWithoutItsSheet() async throws {
        let (a, b) = try await pair(.member), page = try await open(a)
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        let hold = try await takeAndHoldTheAdd(a, at: .reply)
        try await until("it is on its way") { page.add?.stage == .adding(mac: "B", upload: nil) }
        page.model.closeSheet()
        XCTAssertNil(page.add)
        XCTAssertEqual(page.values.begun, SyncBegun(step: .adding(mac: "B")))
        await hold.release()
        try await until("the list has it") { page.names == ["A", "B"] && a.enrollment.state == .idle }
        XCTAssertNil(page.values.begun)
    }

    /// What the library refuses for a while has no sentence in the sheet, and the group has the Add.
    func testAnAddThatTheLibraryHoldsBackIsLeftToTheGroup() async throws {
        let (a, b) = try await pair(.member, others: ["C"]), page = try await open(a), c = macs[1]
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        try await c.coordinator.refresh()
        try await c.leave()
        try await take(a)
        try await until("it waits for the Rotate") { a.enrollment.state == .adding("B", waitingFor: .library(.leavePending)) }
        await settle(a)
        XCTAssertNil(page.add)
        XCTAssertEqual(page.values.begun, SyncBegun(step: .adding(mac: "B")))
    }

    func testAnAddThatIsCancelledFromTheGroup() async throws {
        let (a, _, result) = try await stopped(stops[4], .member), page = try await open(a)
        page.model.actions.cancelBegun()
        try await until("nobody knows yet") { page.values.begun == SyncBegun(step: .cancellingAdd, stop: .iCloud) }
        XCTAssertFalse(page.rows.contains { if case .begun(_, _, let buttons) = $0 { buttons != .none } else { false } }, "a fetch asks again")
        // So another visit does not.
        try await quiet(a, "it has asked")
        let calls = a.log.events.count
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.values.begun?.isCancelling, false)
        await settle(a)
        XCTAssertEqual(a.log.events.count, calls)
        a.letGo()
        a.devices.screenDidUnlockOrWake()
        try await until("it is over") { a.enrollment.state == .idle }
        XCTAssertNil(page.values.begun)
        XCTAssertEqual(adds(in: result.libraryID), [])
    }

    /// The Add was there already. The enrollment forgets it, and the group says it until it is dismissed, whether somebody
    /// looked when it became known or not.
    func testACancelThatComesTooLateIsSaid() async throws {
        for isWatched in [true, false] {
            let (a, b, result) = try await stopped(stops[5], .member), page = try await open(a), name = "watched: \(isWatched)"
            page.model.actions.cancelBegun()
            try await until("nobody knows yet: \(name)") { page.values.begun == SyncBegun(step: .cancellingAdd, stop: .iCloud) }
            if !isWatched { page.model.pageClosed() }
            a.letGo()
            a.devices.screenDidUnlockOrWake()
            if isWatched {
                try await until("the group says so") { a.enrollment.state == .idle && page.values.notices.count == 1 }
                XCTAssertNil(page.values.begun)
                page.model.pageClosed()
            } else {
                try await until("it is known") { if case .added = a.enrollment.state { true } else { false } }
            }
            try await relaunch(a)
            let later = try await open(a)
            let admission = try XCTUnwrap(later.values.admissions.first { $0.name == "B" }, name).admission
            XCTAssertEqual(later.values.notices, [.joined(admission)], name)
            XCTAssertTrue(later.rows.contains(.notice("“B” joined sync.", .notice(.joined(admission)))), name)
            await later.model.dismiss(.notice(.joined(admission)))
            try await until("it is gone: \(name)") { later.values.notices.isEmpty }
            XCTAssertEqual(adds(in: result.libraryID).count, 1, name)
            XCTAssertEqual(b.enrollment.state, .idle, name)
        }
    }
}
