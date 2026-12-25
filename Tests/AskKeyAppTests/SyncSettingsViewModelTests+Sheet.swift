import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Add a Mac to Sync** until the Add begins.
extension SyncSettingsViewModelTests {
    /// The copy goes with the sheet, however that closes. What somebody has copied since stays.
    func testTheCopyOfTheLinkGoesWithTheSheet() async throws {
        let (a, _) = try await pair(.member), page = try await open(a)
        for (closesThePage, other) in [(true, nil), (true, "another app's"), (false, nil), (false, "another app's")] {
            page.model.copy(try await showLink(page))
            XCTAssertNotNil(page.clipboard)
            if let other {
                page.pasteboard.clearContents()
                page.pasteboard.setString(other, forType: .string)
            }
            if closesThePage { page.model.pageClosed() } else { page.window.hasManagementSession = false }
            try await until("the sheet is closed") { page.add == nil && a.devices.syncPairing == nil }
            XCTAssertEqual(page.clipboard, other, "with the page: \(closesThePage)")
            await settle(a)
            if closesThePage { page.model.pageOpened(in: page.window) } else { page.window.hasManagementSession = true }
        }
    }

    /// The link's own time ends the copy, also while the sheet still shows it.
    func testTheCopyOfTheLinkLastsAsLongAsTheLink() async throws {
        let (a, _) = try await pair(.member), page = try await open(a), link = try await showLink(page)
        a.mac.clock.advance(by: link.qrExpiry.timeIntervalSince(a.mac.clock.now()) - 1)
        page.model.copy(link)
        XCTAssertEqual(page.clipboard, link.text)
        try await until("it has expired") { page.clipboard == nil }
        XCTAssertEqual(page.phase, .showingLink(link))
        a.mac.clock.advance(by: 1)
        page.model.copy(link)
        XCTAssertNil(page.clipboard, "a click before the sheet is drawn again")
    }

    func testASheetThatIsClosedEndsItsPairing() async throws {
        let (a, _) = try await pair(.member), page = try await open(a)
        let first = try await showLink(page)
        page.model.copy(first)
        page.model.addActions.cancel()
        try await until("it is over") { page.add == nil && a.enrollment.state == .idle }
        XCTAssertNil(page.clipboard)
        XCTAssertNil(a.devices.syncPairing)
        page.model.copy(first)
        XCTAssertNil(page.clipboard, "a click that comes late")

        // Another one, in a new sheet and then in the same.
        let second = try await showLink(page)
        XCTAssertNotEqual(second, first)
        let publishing = SyncGate()
        inbox.beforeSubmission = { _ in await publishing.pass() }
        page.model.addActions.renew()
        await publishing.arrived()
        inbox.beforeSubmission = nil
        let renewed = a.enrollment.pairing
        page.model.addActions.renew()
        await settle(a)
        await publishing.open()
        try await until("there is another link") { if case .showingLink(let link)? = page.phase { link != second } else { false } }
        XCTAssertTrue(a.enrollment.pairing === renewed, "a second press did nothing")

        // The management session ends, and so do the sheet and the pairing.
        page.window.hasManagementSession = false
        try await until("the sheet is closed") { page.add == nil && a.devices.syncPairing == nil }
        page.window.hasManagementSession = true
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        await settle(a)
        XCTAssertNil(page.add)
        XCTAssertEqual(a.enrollment.state, .idle)

        // So do they with the page.
        _ = try await showLink(page)
        page.model.pageClosed()
        try await until("nothing is open") { a.devices.syncPairing == nil }
        XCTAssertNil(page.add)
    }

    func testAnExpiredLinkOffersAnother() async throws {
        let (a, b) = try await pair(.member), page = try await open(a), link = try await showLink(page)
        XCTAssertEqual(page.add?.hasCopied, false)
        page.model.copy(link)
        XCTAssertEqual(page.add?.hasCopied, true)
        a.mac.clock.advance(by: link.qrExpiry.timeIntervalSince(a.mac.clock.now()) + DeviceCoordinator.sessionExtension + 1)
        await a.enrollment.pairing?.tick()
        XCTAssertEqual(page.add?.stage, .linkExpired)
        try await until("its copy is gone too") { page.clipboard == nil }
        page.model.addActions.renew()
        try await until("there is another link") { if case .showingLink(let other)? = page.phase { other != link } else { false } }
        XCTAssertEqual(page.add?.hasCopied, false)
        await page.model.cancelAdd()

        // Once a Mac has answered, another link would be another pairing.
        b.mac.clock.advance(by: a.mac.clock.now().timeIntervalSince(b.mac.clock.now()))
        _ = try await showLink(page)
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing))
        _ = try await pairing.exchangeToCodes()
        try await until("the code is asked for") { if case .enteringJoinerCode? = page.phase { true } else { false } }
        a.mac.clock.advance(by: 3_600)
        await a.enrollment.pairing?.tick()
        XCTAssertEqual(page.add?.stage, .pairing(.ended(.expired)))
        page.model.addActions.close()

        _ = try await showLink(page)
        await settle(a)
        a.enrollment.pairing?.abandon()
        XCTAssertEqual(page.add?.stage, .pairing(.ended(.cancelled)))
        page.model.addActions.close()
        XCTAssertEqual(a.enrollment.state, .idle, "what the person has read is done with")
    }

    /// Nothing begins, and the sheet says why. The next one starts anew.
    func testARefusedStart() async throws {
        let (a, _) = try await pair(.member), page = try await open(a)
        for error in [DeviceTransportError.networkUnavailable, .connectionLost, .rateLimited(retryAfter: 60)] {
            inbox.failNextSends(with: [error])
            await page.model.addMac()
            XCTAssertEqual(page.add?.stage, .refused(.device(.iCloudUnavailable)), "\(error)")
            page.model.addActions.close()
        }
        a.script.managementActive = false
        page.model.actions.addMac()
        try await until("it is refused") { page.add?.stage == .refused(.device(.managementRequired)) }
        page.model.addActions.close()
        XCTAssertEqual(a.enrollment.state, .idle)
        a.script.managementActive = true
        _ = try await showLink(page)
        await page.model.cancelAdd()
    }

    /// The consent has to say how many decisions end, so without their number nothing begins.
    func testAFounderWhoseDecisionsCannotBeReadIsRefused() async throws {
        let (a, _) = try await pair(.founder), page = try await open(a)
        try a.mac.execute("ALTER TABLE sync_records RENAME TO synthetic")
        await page.model.addMac()
        XCTAssertEqual(page.add?.stage, .refused(.other))
        XCTAssertNil(a.devices.syncPairing)
        page.model.addActions.close()
        try a.mac.execute("ALTER TABLE synthetic RENAME TO sync_records")
        _ = try await showLink(page)
    }

    /// The library has refused the Mac by the time that the person consents.
    func testAConsentThatTheLibraryRefuses() async throws {
        let (a, _) = try await pair(.member, others: ["C"]), page = try await open(a), c = services(on: macs[1])
        await c.launch()
        _ = try await showLink(page)
        let pairing = try await SyncTestEnrollment(a, c, memberSide: XCTUnwrap(a.enrollment.pairing)), code = try await pairing.exchangeToCodes()
        await page.model.enter(code.formatted)
        await page.model.consent(allowRemote: nil)
        XCTAssertEqual(page.add?.stage, .refused(.stillListed), "C is a member already")
        XCTAssertNil(a.devices.syncPairing, "the session is over")
        XCTAssertEqual(a.prompts, 0)
        page.model.addActions.close()
        XCTAssertEqual(a.enrollment.state, .idle)
    }
}
