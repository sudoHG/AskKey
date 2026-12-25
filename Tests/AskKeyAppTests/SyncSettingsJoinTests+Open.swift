import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// How long the sheet and the management session stay open, and what a cancel is for after the join.
extension SyncSettingsJoinTests {
    /// The person keeps the sheet open until the other Mac has added this one. It goes on to the plan by itself.
    func testAnOpenSheetGoesOnToThePlan() async throws {
        try await start()
        let page = try await open()
        try await confirm(page)
        try await add()
        try await pass(10)
        try await until("the group shows the plan") { page.join(.planReady(addedBy: "A")) }
        XCTAssertEqual(page.join, SyncJoinValues(stage: .plan(SyncMergePlanValues(added: 0, joining: 2), isChanged: false)))
        XCTAssertEqual(page.rows.last, row("“A” added this Mac.", .reviewMerge))
        XCTAssertNil(page.window.errorMessage)
    }

    /// Nothing asks for an authentication while the person fetches the link from the other Mac.
    func testTheSheetAndContinueKeepTheSessionOpen() async throws {
        try await start()
        let limit = 0.5, page = try await open(idleLimit: limit)
        for continues in [false, true] {
            try manage()
            page.window.hasManagementSession = true
            page.window.renewManagementSession()
            /// Both limits are nearly over by then, and the window's is as soon as something else may run.
            func wait() -> TimeInterval {
                Thread.sleep(forTimeInterval: limit)
                b.mac.vaultLead.withLock { $0 += Vault.managementSessionIdleLimit - 30 }
                return ProcessInfo.processInfo.systemUptime
            }
            var pressed = wait()
            page.model.actions.joinLibrary?()
            if continues {
                pressed = wait()
                page.model.joinActions.open("synthetic")
            }
            b.mac.vaultLead.withLock { $0 += Vault.managementSessionIdleLimit - 30 }
            XCTAssertTrue(b.mac.vault.hasActiveManagementSession, "continues: \(continues)")
            try await until("the window's session is over") { !page.window.hasManagementSession }
            XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime - pressed, limit / 2, "continues: \(continues)")
            try await until("the sheet is closed") { page.join == nil }
        }
    }

    /// This Mac is a member, and adds another one before anybody has dismissed the join.
    func testACancelAfterTheJoinIsForTheAdd() async throws {
        try await beginWaiting()
        // Both Macs run in this process, where one session keeps the management session of both open.
        a.devices.syncPairing?.finish()
        let page = try await open()
        try await add()
        try await passUntil(page, .planReady(addedBy: "A"))
        try await join.merge(allowRemote: true)
        XCTAssertEqual(join.state?.step, .joined)
        try await until("nothing has begun") { page.values.begun == nil }
        page.model.actions.addMac()
        try await until("there is a link") { if case .showingLink? = page.phase { true } else { false } }
        let c = try await idle("C")
        c.mac.clock.advance(by: b.mac.clock.now().timeIntervalSince(c.mac.clock.now()))
        let pairing = try await SyncTestEnrollment(b, c, memberSide: XCTUnwrap(b.enrollment.pairing))
        _ = try await pairing.confirm { try await self.b.enrollment.consent(allowRemote: true) }
        b.stop(at: { $0.isAdd }, saved: false)
        await b.enrollment.pairing?.tick()
        try await until("the Add waits") { page.values.begun == SyncBegun(step: .adding(mac: "C"), stop: .iCloud) }
        let prompts = b.prompts
        await page.model.cancelBegun()
        XCTAssertEqual(page.values.begun?.step, .cancellingAdd)
        XCTAssertEqual(b.prompts, prompts)
        b.letGo()
        page.model.closeSheet()
    }
}
