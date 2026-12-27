import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A founding that no Add belongs to, as the group shows it, and a Mac that is still on the list.
extension SyncSettingsViewModelTests {
    static func founding(isRunning: Bool = false, _ stop: SyncStop? = nil) -> SyncBegun {
        SyncBegun(step: .founding(isRunning: isRunning), stop: stop)
    }

    private func buttons(_ page: SyncTestPage) -> SyncSettingsPresentation.BegunButtons? {
        for case .begun(let line, _, let buttons) in page.rows where line.text == "The synced library isn't in iCloud yet." { return buttons }
        return nil
    }

    /// A has cancelled its first Add. The Found had got through, so its founding stands alone.
    private func leftByAnAdd(line: UInt = #line) async throws -> (a: SyncServicesMac, page: SyncTestPage, prompts: Int) {
        let (a, _, _) = try await stopped(stops[3], .founder)
        a.letGo()
        let page = try await open(a, line: line)
        await page.model.cancelBegun()
        try await until("the founding stands alone", line: line) { page.values.begun == Self.founding() }
        XCTAssertEqual(page.model.enrollment.state, .idle, line: line)
        return (a, page, a.prompts)
    }

    /// A has begun a founding without an answer, and the App was opened again since.
    private func leftByARelaunch(saved: Bool = false, line: UInt = #line) async throws -> (a: SyncServicesMac, page: SyncTestPage) {
        let (a, _) = try await pair(.founder), founding = try a.sync.newFounding(named: "Synthetic Mac")
        a.stop(at: { $0.isFound }, saved: saved)
        let grant = try await a.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
        await assertThrows(SyncTransportError.other) { try await a.sync.found(founding, allowRemote: true, approvedBy: grant) }
        a.letGo()
        try await relaunch(a)
        let page = try await open(a, line: line)
        try await until("the founding stands", line: line) { page.values.begun == Self.founding() }
        XCTAssertEqual(buttons(page), .continueAdd(isEnabled: true), line: line)
        return (a, page)
    }

    func testAFoundingThatAnAddLeftGoesOn() async throws {
        let (a, page, prompts) = try await leftByAnAdd()
        page.model.actions.continueAdd()
        page.model.actions.continueAdd()
        try await until("this Mac is a member") { a.isRunning && page.members == ["Synthetic Mac"] && page.values.begun == nil }
        XCTAssertEqual(a.prompts, prompts, "CloudKit has the Found, so nothing is signed")
        XCTAssertNil(page.add)
        try await until("a key is offered") { page.keyRow?.buttons == ["Later", "Create…"] }
        XCTAssertNil(page.window.errorMessage)
    }

    /// The Found has to be sent again, which the person has to consent to once more.
    func testAFoundingAsksForItsConsent() async throws {
        let (a, page) = try await leftByARelaunch()
        page.model.joinLibrary()
        await page.model.continueBegun()
        XCTAssertEqual(a.prompts, 0, "nothing starts over another sheet")
        page.model.leaveJoinSheet()
        a.script.authenticationResults = [.cancelled, .failed]
        for _ in 0..<2 {
            await page.model.continueBegun()
            try await until("it stands, and nothing is said") { page.values.begun == Self.founding() }
        }
        a.script.duringAuthentication = {
            XCTAssertEqual(page.values.begun, Self.founding(isRunning: true))
            XCTAssertEqual(self.buttons(page), .working)
            await page.model.continueBegun()
            await page.model.cancelBegun()
        }
        await page.model.continueBegun()
        try await until("this Mac is a member") { a.isRunning && page.values.begun == nil }
        XCTAssertEqual(a.script.authenticationReasons, .init(repeating: "start a new synced library", count: 3))
        XCTAssertNil(page.window.errorMessage)
    }

    /// It goes on without the page, and stays without a connection.
    func testAFoundingWithoutAConnection() async throws {
        let (a, page) = try await leftByARelaunch()
        for error in [SyncTransportError.networkUnavailable, .rateLimited(retryAfter: 1), .other] {
            // The first step makes the transport, which then stays.
            if a.sync.running == nil { a.prepare { $0.failNext(.fetchRecords, with: error) } } else { a.mac.transport.failNext(.fetchRecords, with: error) }
            await page.model.continueBegun()
            try await until("it stands: \(error)") { page.values.begun == Self.founding(error == .other ? nil : .iCloud) }
            XCTAssertEqual(buttons(page), .continueAdd(isEnabled: true), "\(error)")
            a.mac.clock.advance(by: SyncTransportWait.standard)
        }
        await page.model.continueBegun()
        try await until("this Mac is a member") { a.isRunning && page.values.begun == nil && page.members == ["Synthetic Mac"] }
    }

    /// While the system asks, the end of the page or of the session is **Cancel**, whatever the person then answers. Once they
    /// are authenticated the founding goes on without the page.
    func testThePageClosesUnderAFounding() async throws {
        let (a, page) = try await leftByARelaunch()
        let ways: [(name: String, leave: () -> Void, comeBack: () -> Void)] = [
            ("the page", { page.model.pageClosed() }, { page.model.pageOpened(in: page.window) }),
            ("the session", { page.window.hasManagementSession = false }, { page.window.hasManagementSession = true }),
        ]
        for (way, leave, comeBack) in ways {
            var isCancelled = false
            a.script.duringAuthentication = {
                leave()
                for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
                isCancelled = Task.isCancelled
            }
            await page.model.continueBegun()
            XCTAssertTrue(isCancelled, "the system closes its prompt: \(way)")
            comeBack()
            try await quiet(a, "nothing goes on: \(way)")
            XCTAssertEqual(page.values.begun, Self.founding(), way)
            XCTAssertEqual(buttons(page), .continueAdd(isEnabled: true), way)
            XCTAssertFalse(a.isRunning, way)
        }
        a.script.duringAuthentication = nil
        let hold = a.hold(.send, at: .request)
        page.model.actions.continueAdd()
        await hold.reached()
        page.model.pageClosed()
        await hold.release()
        try await until("this Mac is a member") { a.isRunning }
        XCTAssertEqual(a.prompts, 3)
        page.model.pageOpened(in: page.window)
        try await until("the row is gone") { page.values.begun == nil && page.members == ["Synthetic Mac"] }
    }

    /// The page closes while CloudKit is still being asked whether the Found got through.
    func testThePageClosesBeforeAFoundingAsks() async throws {
        for (cancel, needsConsent, endsSession) in [(false, true, false), (true, true, false), (false, true, true),
                                                    (false, false, false), (true, false, false)] {
            let (a, page) = try await leftByARelaunch(saved: cancel || !needsConsent)
            // With the Found but without its tip, Cancel has to go on and ask to write the tip.
            if cancel && needsConsent { server.deleteRecord(named: SyncRecordName.tip.text, in: try XCTUnwrap(server.libraries.first)) }
            var hold: InMemorySyncTransport.Hold?
            a.prepare { hold = $0.holdNext(.fetchRecords, at: .request) }
            let action = Task {
                if cancel { await page.model.cancelBegun() } else { await page.model.continueBegun() }
            }
            try await until("it asks for the Found") { hold != nil }
            await hold?.reached()
            if endsSession {
                a.mac.vault.endManagementSession()
                page.window.hasManagementSession = false
                await settle(a)
                // A new session does not revive the earlier press.
                try a.mac.vault.beginManagementSession(using: .accepted)
                page.window.hasManagementSession = true
            } else { page.model.pageClosed() }
            await hold?.release()
            await action.value
            XCTAssertEqual(a.prompts, 0)
            if needsConsent {
                XCTAssertEqual(page.model.startOverState, .stopped(nil))
                if !endsSession { page.model.pageOpened(in: page.window) }
                try await until("the founding waits") { page.values.begun == Self.founding() }
                await page.model.continueBegun()
                XCTAssertEqual(a.prompts, 1)
            }
            try await until("this Mac is a member") { a.isRunning }
        }
    }

    /// Another visit begins with every change of an Add that ends, just before the change is there.
    private static func reopenWhileItEnds(_ page: SyncTestPage) {
        withObservationTracking { _ = page.model.enrollment.state } onChange: {
            MainActor.assumeIsolated {
                if case .ending = page.model.enrollment.state {
                    page.model.pageClosed()
                    page.model.pageOpened(in: page.window)
                }
                reopenWhileItEnds(page)
            }
        }
    }

    /// Each visit asks what became of a cancelled Add. If that has just ended, its founding is the person's to give up.
    func testAVisitDoesNotGiveAFoundingUp() async throws {
        let (a, _, _) = try await stopped(stops[3], .founder), page = try await open(a), prompts = a.prompts
        a.letGo()
        try await until("the founding is known") { page.model.isFounding }
        Self.reopenWhileItEnds(page)
        await page.model.enrollment.cancel()
        try await until("the founding stands alone") { page.model.enrollment.state == .idle && page.values.begun == Self.founding() }
        try await quiet(a, "nobody goes on with it")
        XCTAssertEqual(page.values.begun, Self.founding())
        XCTAssertFalse(a.isRunning)
        XCTAssertEqual(a.prompts, prompts)
    }

    /// The end of the page closes the system's prompt, as **Cancel** does there, also if the system says yes at that moment.
    func testThePageClosesWhileAFoundingAsks() async throws {
        let (a, page) = try await leftByARelaunch()
        var isCancelled = false
        a.script.duringAuthentication = {
            page.model.pageClosed()
            isCancelled = Task.isCancelled
        }
        await page.model.continueBegun()
        XCTAssertTrue(isCancelled)
        a.script.duringAuthentication = nil
        page.model.pageOpened(in: page.window)
        try await until("it stands, and nothing is said") { page.values.begun == Self.founding() }
        XCTAssertEqual(server.libraries.count, 1, "the zone was there before")
        XCTAssertNil(page.window.errorMessage)
        await page.model.continueBegun()
        try await until("this Mac is a member") { a.isRunning && page.values.begun == nil }
        XCTAssertEqual(a.prompts, 2)
    }

    func testAFoundingIsGivenUp() async throws {
        let (a, page) = try await leftByARelaunch()
        a.prepare { $0.failNext(.scanZone, with: .timedOut) }
        await page.model.cancelBegun()
        try await until("nobody knows whether it is there") { page.values.begun == Self.founding(.iCloud) }
        a.mac.clock.advance(by: SyncTransportWait.standard)
        page.model.actions.cancelBegun()
        page.model.actions.cancelBegun()
        try await until("it is gone") { page.values.state == .noLibrary && page.values.begun == nil }
        XCTAssertEqual(page.canStart, true)
        XCTAssertEqual(a.prompts, 0)
        XCTAssertNil(page.window.errorMessage)
    }

    /// CloudKit has the library by then, so the founding goes on, as after **Continue**.
    func testACancelOfAFoundingThatComesTooLate() async throws {
        let (a, page, prompts) = try await leftByAnAdd()
        await page.model.cancelBegun()
        try await until("this Mac is a member") { a.isRunning && page.values.begun == nil && page.members == ["Synthetic Mac"] }
        XCTAssertEqual(a.prompts, prompts)
        XCTAssertNil(page.window.errorMessage)
    }

    /// Another account is signed in. The row says so, and the founding can still be given up.
    func testAFoundingOfAnotherAccount() async throws {
        let (a, page) = try await leftByARelaunch()
        a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await a.devices.accountMayHaveChanged()
        await page.model.continueBegun()
        try await until("it says why") { page.values.begun == Self.founding(.otherAccount) }
        XCTAssertEqual(page.values.state, .unfinished)
        XCTAssertNil(page.questionRow)
        await page.model.cancelBegun()
        try await until("it is gone") { page.values.state == .noLibrary && page.values.begun == nil }
        XCTAssertEqual(a.prompts, 0)
    }

    func testTheVaultsSessionEndsBeforeAFoundingGoesOn() async throws {
        for continues in [true, false] {
            let (a, page) = try await leftByARelaunch()
            a.mac.vault.endManagementSession()
            if continues { await page.model.continueBegun() } else { await page.model.cancelBegun() }
            XCTAssertFalse(page.window.hasManagementSession, "the page locks: \(continues)")
            XCTAssertEqual(page.values.begun, Self.founding(), "\(continues)")
            XCTAssertEqual(a.prompts, 0)
        }
    }

    func testWhatStopsAFounding() {
        let cases: [(any Error, SyncStop?)] = [
            (SyncUnavailable(state: .waiting(.accountChanged)), .otherAccount), (SyncUnavailable(state: .waiting(.noAccount)), .iCloud),
            (SyncTransportError.networkUnavailable, .iCloud), (SyncTransportError.notResponding, .notResponding),
            (SyncTransportError.quotaExceeded, .storageFull), (SyncCoordinatorError.needsNewerVersion, .needsNewerVersion),
            (SyncCoordinatorError.notApplied, .iCloud), (SyncTransportError.other, nil), (DeviceIdentityError.authenticationCancelled, nil),
            (DeviceIdentityError.authenticationFailed, nil), (SyncStorageError.writerMarkRegression, nil),
        ]
        for (error, stop) in cases { XCTAssertEqual(SyncStop(ofFounding: error), stop, "\(error)") }
    }

    // MARK: A Mac that is still on the list

    /// C has ended sync on its own side only. It cannot be added before its old entry is removed.
    func testAMacThatIsStillListed() async throws {
        let (a, page, others) = try await openLibrary(["C"]), c = services(on: others[0])
        await c.launch()
        try c.mac.vault.endSyncOnThisMac()
        c.sync.compare()
        try await until("C has ended it") { c.state == .ended(.left) }
        func consent() async throws -> SyncEnrollmentPairing {
            _ = try await showLink(page)
            let pairing = try await SyncTestEnrollment(a, c, memberSide: XCTUnwrap(a.enrollment.pairing)), code = try await pairing.exchangeToCodes()
            await page.model.enter(code.formatted)
            await page.model.consent(allowRemote: nil)
            return pairing.joinerSide
        }
        let refused = try await consent()
        XCTAssertEqual(page.add?.stage, .refused(.stillListed))
        XCTAssertEqual(a.prompts, 0)
        page.model.addActions.close()
        await refused.cancel()

        try await openRemove(page, others[0])
        answer(page, isLost: false)
        page.removing.remove()
        try await until("the old entry is gone") { page.remove == nil && page.members == ["A"] }
        _ = try await consent()
        guard case .pairing(.showingMemberCode)? = page.add?.stage else { return XCTFail("\(String(describing: page.add?.stage))") }
        await page.model.cancelAdd()
    }
}
