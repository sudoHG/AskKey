import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Join a Synced Library** and the group on the joining Mac, B (credential-sync spec → Mac App and copy). A's part is the
/// test's. Synthetic values only.
final class SyncSettingsJoinTests: SyncJoinTestCase {
    private let previousLanguage = AppLanguage.current
    private var pages: [SyncTestPage] = []

    override func tearDown() async throws {
        for page in pages { page.model.pageClosed() }
        pages = []
        try await super.tearDown()
        AppLanguage.current = previousLanguage
    }

    /// Opens B's page, and waits for its first read.
    private func open(line: UInt = #line) async throws -> SyncTestPage {
        let page = try SyncTestPage(b)
        pages.append(page)
        page.model.pageOpened(in: page.window)
        try await until("the page has read", line: line) { page.values.state != .undetermined }
        return page
    }

    /// B's sheet has the link that A shows, and B has sent its request.
    private func paste(_ page: SyncTestPage, after problem: SyncLinkProblem? = nil, line: UInt = #line) async throws {
        page.model.actions.joinLibrary?()
        XCTAssertEqual(page.join, SyncJoinValues(stage: .link(problem)), line: line)
        try await pair { link in
            page.model.joinActions.open(link)
            XCTAssertEqual(page.join, SyncJoinValues(stage: .connecting), line: line)
            try await self.until("B has sent its request", line: line) { page.join?.stage == .pairing(.waitingForChallenge) }
        }
    }

    /// Both codes are on their screens. Returns A's.
    private func exchange(_ page: SyncTestPage, line: UInt = #line) async throws -> String {
        try await paste(page, line: line)
        let code = try await enrollment.consent().formatted
        guard case .pairing(.showingJoinerCode)? = page.join?.stage else { throw DeviceMessengerError.notAwaitingConfirmation }
        return code
    }

    /// B has confirmed in its sheet, which stays open, and waits for its Add.
    private func confirm(_ page: SyncTestPage, line: UInt = #line) async throws {
        let code = try await exchange(page, line: line)
        await page.model.enterMemberCode(code)
        try await hasConfirmed()
        try await until("the sheet waits", line: line) { page.join == SyncJoinValues(stage: .waiting(.add)) && page.join(.waiting(.add)) }
    }

    private func passUntil(_ page: SyncTestPage, _ step: SyncJoinStep, stop: SyncStop? = nil, line: UInt = #line) async throws {
        try await pass(5 * 60, line: line)
        try await until("the group says \(step)", line: line) { page.join(step, stop: stop) }
    }

    private let startRow = SyncSettingsPresentation.Row.start(isEnabled: true)
    private func row(_ text: String, stop: SyncStop? = nil, _ buttons: SyncSettingsPresentation.BegunButtons) -> SyncSettingsPresentation.Row {
        .begun(.init(text: text, isWarning: false), stop: stop.map(SyncSettingsPresentation.line(of:)), buttons)
    }

    // MARK: The whole way

    func testAJoinFromTheLinkToTheLibrary() async throws {
        try await start()
        let page = try await open()
        page.pasteboard.setString("synthetic", forType: .string)
        XCTAssertEqual(page.rows.last, startRow)
        let code = try await exchange(page), codes = page.join?.stage
        XCTAssertTrue(page.values.isPairing)
        XCTAssertEqual(page.rows.last, .start(isEnabled: false))
        await page.model.enterMemberCode("12")
        XCTAssertEqual(page.join, SyncJoinValues(stage: try XCTUnwrap(codes), feedback: .pairing(.invalidCodeFormat)))
        await page.model.enterMemberCode(code == "000 000" ? "000001" : "000000")
        XCTAssertEqual(page.join?.feedback, .pairing(.wrongCode(attemptsRemaining: 2)))
        guard case .pairing(.showingJoinerCode(let shown, let peer, 2))? = page.join?.stage else { return XCTFail("the codes are gone") }

        // The codes stay on screen while the system asks. Then the person has to confirm once more.
        b.script.authenticationResults = [.cancelled, .failed]
        var asked: [SyncJoinValues.Stage?] = []
        b.script.duringAuthentication = {
            await page.model.confirmJoin()
            await page.model.enterMemberCode(code)
            asked.append(page.join?.stage)
            XCTAssertEqual(page.join?.feedback, .authenticating)
        }
        await page.model.enterMemberCode(code)
        let accepted = SyncJoinValues.Stage.pairing(.memberCodeAccepted(peer: peer))
        XCTAssertEqual(page.join, SyncJoinValues(stage: accepted, feedback: .pairing(.authenticationCancelled)))
        await page.model.confirmJoin()
        XCTAssertEqual(page.join, SyncJoinValues(stage: accepted, feedback: .pairing(.authenticationFailed)))
        XCTAssertNil(try stored)
        page.model.joinActions.confirm()
        try await until("B has confirmed") { try self.stored != nil }
        try await hasConfirmed()
        XCTAssertEqual(asked, [.pairing(.showingJoinerCode(shown, peer: peer, attemptsRemaining: 2)), accepted, accepted])
        XCTAssertEqual(b.script.authenticationReasons, Array(repeating: "join a synced library", count: 3), "one press, one prompt")
        try await until("it waits") { page.join(.waiting(.add)) }
        XCTAssertEqual(page.join, SyncJoinValues(stage: .waiting(.add)))
        XCTAssertEqual(page.rows.last, row("Waiting for the other Mac", .cancel))

        // From here on closing ends nothing.
        page.model.joinActions.close()
        try await until("the sheet is closed") { page.join == nil }
        await settle(b)
        try assertItWaits()
        XCTAssertTrue(join.isWatched, "the group shows the wait")
        try await add()
        try await pass(10)
        try await until("the group says so") { page.join(.planReady(addedBy: "A")) }
        XCTAssertEqual(page.rows.last, row("“A” added this Mac.", .reviewMerge))
        XCTAssertNil(page.join, "nobody opened it")
        XCTAssertEqual(page.clipboard, "synthetic", "a used link opens nothing, so the pasteboard is left alone")
    }

    /// The sheet follows the join too, and closes if that ends as another Mac decides.
    func testAnOpenSheetFollowsTheJoin() async throws {
        try await start()
        let page = try await open()
        try await confirm(page)
        b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
        try await pass(10)
        try await until("it says why") { page.join == SyncJoinValues(stage: .waiting(.add), stop: .iCloud) }
        // It names a head of A's that never comes, so the library is not all here.
        let add = try await a.sync.withCoordinator { try await self.append(on: $0, naming: 1_000_000) }
        try await pass(5 * 60)
        try await until("it reads the library") { page.join == SyncJoinValues(stage: .waiting(.library)) }
        XCTAssertEqual(page.rows.last, row("Getting the library…", .cancel))
        try await pass(11 * 60)
        try await until("it names the other Mac") { page.join == SyncJoinValues(stage: .waiting(.changes(from: "A"))) }
        XCTAssertTrue(page.join(.waiting(.changes(from: "A"))))
        _ = try await a.sync.withCoordinator {
            try await $0.append { pass in
                let epoch = pass.chain.state.newestEpoch + 1
                return SyncChainDraft(
                    body: .remove(target: add.digest, exposure: .replacedOrReset, newEpoch: epoch, departed: [], recoveryKey: .keep),
                    epochKeys: pass.keyring.epochKeys.merging([epoch: .init(size: .bits256)]) { $1 })
            }
        }
        try await pass(5 * 60)
        try await until("it is closed") { page.join == nil && page.values.state == .ended(.removed) }
        XCTAssertEqual(page.rows.first, .notice("“A” removed this Mac from sync.", .end))
        // Nothing of the old sheet is left in the way.
        page.model.actions.joinLibrary?()
        XCTAssertEqual(page.join, SyncJoinValues(stage: .link(nil)))
    }

    // MARK: The link

    func testALinkThatOpensNothing() async throws {
        try await start()
        let page = try await open()
        page.model.actions.joinLibrary?()
        for text in ["synthetic", "https://example.com/pair", PairingQRPayload.prefix + "synthetic"] {
            page.model.joinActions.open(text)
            try await until("it is no sync link") { page.join == SyncJoinValues(stage: .link(.notALink)) }
        }
        let expired = SyncScreenStates.link(expiresAt: b.mac.clock.now()).text
        page.model.joinActions.open(expired)
        try await until("it has expired") { page.join == SyncJoinValues(stage: .link(.expired)) }
        XCTAssertNil(join.pairing)

        // The same sheet takes another one. A second press meanwhile does nothing.
        try await pair { link in
            page.model.joinActions.open(link)
            page.model.joinActions.open("synthetic")
            try await self.until("B has sent its request") { page.join?.stage == .pairing(.waitingForChallenge) }
        }
        // It expires before A has answered.
        advance(by: Self.hour)
        await enrollment.joinerSide.tick()
        XCTAssertEqual(page.join?.stage, .pairing(.ended(.expired)))
        page.model.joinActions.close()
        try await until("it is closed") { page.join == nil }
    }

    func testWhatKeepsAJoinFromStarting() async throws {
        try await start()
        let page = try await open()
        b.script.managementActive = false
        page.model.actions.joinLibrary?()
        page.model.joinActions.open(SyncScreenStates.link(expiresAt: b.mac.clock.now() + 60).text)
        try await until("it is refused") { page.join == SyncJoinValues(stage: .refused(.device(.managementRequired))) }
        page.model.joinActions.close()
        try await until("it is closed") { page.join == nil }
        b.script.managementActive = true
        try await confirm(page)

        let device = SyncStartRefusal.device
        let cases: [(any Error, SyncStartRefusal)] = [
            (SyncEnrollmentRefusal.devices(.accountUnavailable(.noAccount)), device(.accountUnavailable(.noAccount))),
            (SyncUnavailable(state: .waiting(.accountChanged)), device(.accountUnavailable(.accountChanged))),
            (SyncTransportError.networkUnavailable, device(.iCloudUnavailable)), (SyncTransportError.timedOut, device(.iCloudUnavailable)),
            (DeviceTransportError.networkUnavailable, device(.iCloudUnavailable)), (DeviceTransportError.connectionLost, device(.iCloudUnavailable)),
            (DeviceTransportError.rateLimited(retryAfter: 3), device(.iCloudUnavailable)), (DeviceTransportError.serviceUnavailable, device(.iCloudUnavailable)),
            (SyncCoordinatorError.needsNewerVersion, .needsNewerVersion), (DeviceIdentityError.unusable, device(.identityUnusable)),
            (SyncEnrollmentRefusal.unreadable, .unreadable), (SyncEnrollmentRefusal.unfinished, .other), (SyncEnrollmentRefusal.inLibrary, .other),
            (SyncCoordinatorError.forkOpen, .other), (DeviceMessengerError.sessionEnded, .other), (DeviceTransportError.recipientUnreachable, .other),
        ]
        for (error, refusal) in cases { XCTAssertEqual(SyncStartRefusal(joining: error), refusal, "\(error)") }
    }

    /// The link names a Mac that shows no link any more, so B looks for it until the link has expired. The same sheet takes
    /// another one.
    func testAMacThatIsNotThere() async throws {
        try await start()
        let page = try await open()
        page.model.actions.joinLibrary?()
        page.model.joinActions.open(SyncScreenStates.link(expiresAt: b.mac.clock.now() + 60).text)
        try await until("it has expired") { page.join == SyncJoinValues(stage: .link(.expired)) }
        try await until("the pairing is over") { self.b.devices.syncPairing == nil }
        // Only B's clock has gone on while it looked.
        a.mac.clock.advance(by: b.mac.clock.now().timeIntervalSince(a.mac.clock.now()))
        try await paste(page, after: .expired)
    }

    func testTheSearchForTheOtherMacIsCancelled() async throws {
        try await start()
        let page = try await open(), isAsked = Flag(), release = DispatchSemaphore(value: 0)
        // Ends by itself, so that this can't hang.
        inbox.onNamedFetch = { if !isAsked.raise() { _ = release.wait(timeout: .now() + 5) } }
        page.model.actions.joinLibrary?()
        page.model.joinActions.open(SyncScreenStates.link(expiresAt: b.mac.clock.now() + 60).text)
        try await until("it looks for the other Mac") { isAsked.isRaised }
        XCTAssertNotNil(b.devices.syncPairing)
        XCTAssertEqual(page.join, SyncJoinValues(stage: .connecting))
        page.model.joinActions.cancel()
        XCTAssertNil(page.join)
        release.signal()
        try await until("the pairing is over") { self.b.devices.syncPairing == nil }
        XCTAssertNil(page.join)
        inbox.onNamedFetch = nil
    }

    /// The connection is so slow that the session is over by the time that B's request gets through.
    func testASessionThatIsOverBeforeItHasBegun() async throws {
        try await start()
        let page = try await open(), clock = b.mac.clock, sender = b.mac.card.deviceID.text, memberSide = try a.devices.beginSyncPairing()
        try await memberSide.prepare()
        let link = try await SyncTestEnrollment.show(memberSide, a).text
        inbox.beforeSubmission = { if $0.sender == sender { clock.advance(by: 60 * 60) } }
        page.model.actions.joinLibrary?()
        page.model.joinActions.open(link)
        try await until("it is over") { page.join == SyncJoinValues(stage: .pairing(.ended(.expired))) }
        await settle(b)
        XCTAssertEqual(page.join, SyncJoinValues(stage: .pairing(.ended(.expired))))
        XCTAssertNil(b.devices.syncPairing)
        inbox.beforeSubmission = nil
        memberSide.finish()
    }

    // MARK: Before the confirmation

    /// The third one ends the pairing, and the next sheet begins with a link.
    func testAThirdWrongCode() async throws {
        try await start()
        let page = try await open(), code = try await exchange(page), wrong = code == "000 000" ? "000001" : "000000"
        for remaining in [2, 1] {
            await page.model.enterMemberCode(wrong)
            XCTAssertEqual(page.join?.feedback, .pairing(.wrongCode(attemptsRemaining: remaining)))
        }
        await page.model.enterMemberCode(wrong)
        XCTAssertEqual(page.join, SyncJoinValues(stage: .pairing(.ended(.codeMismatch))))
        page.model.joinActions.close()
        try await until("it is closed") { page.join == nil }
        XCTAssertNotNil(join.pairing, "the flow keeps the last one")
        try await confirm(page)
        XCTAssertEqual(b.script.authenticationReasons.count, 1)
    }

    /// Whatever closes the sheet: nothing is signed or stored, A is told, and the next one begins with a link.
    func testASheetThatIsClosedEndsItsPairing() async throws {
        let ends: [(String, (SyncTestPage) -> Void)] = [
            ("the person cancels", { $0.model.joinActions.cancel() }),
            ("the page closes", { $0.model.pageClosed() }),
            ("management is locked", { $0.window.hasManagementSession = false }),
        ]
        for (name, end) in ends {
            for isAsking in [false, true] {
                let name = "\(name), under the prompt: \(isAsking)"
                try await start()
                let page = try await open(), code = try await exchange(page)
                if isAsking {
                    b.script.duringAuthentication = {
                        end(page)
                        try? await self.until("the pairing is over") { self.b.devices.syncPairing == nil }
                    }
                    await page.model.enterMemberCode(code)
                    b.script.duringAuthentication = nil
                } else { end(page) }
                try await until("it is over: \(name)") { page.join == nil && self.b.devices.syncPairing == nil }
                try await until("A has heard of it: \(name)") {
                    await self.enrollment.memberSide.tick()
                    return self.enrollment.memberSide.phase == .ended(.cancelledByPeer)
                }
                XCTAssertNil(try stored, name)
                XCTAssertNil(try b.mac.vault.syncBinding(), name)
                XCTAssertNil(page.window.errorMessage, name)

                page.window.hasManagementSession = true
                page.model.pageOpened(in: page.window)
                await settle(b)
                XCTAssertNil(page.join, "the next visit begins without one: \(name)")
                page.model.actions.joinLibrary?()
                XCTAssertEqual(page.join, SyncJoinValues(stage: .link(nil)), name)
                page.model.joinActions.cancel()
            }
        }
    }

    /// The confirmation is stored in the moment in which the person cancels. The sheet closes, and the join goes on.
    func testACancelThatComesAfterTheConfirmation() async throws {
        try await start()
        let page = try await open()
        try await confirm(page)
        page.model.joinActions.cancel()
        XCTAssertNil(page.join)
        await settle(b)
        try assertItWaits()
        XCTAssertEqual(b.script.authenticationReasons.count, 1)
        page.model.pageClosed()
        XCTAssertFalse(join.isWatched)
        try assertItWaits()
    }

    func testThereIsOneSheetAtATime() async throws {
        try await start()
        let page = try await open()
        try await paste(page)
        let stage = page.join?.stage
        page.model.actions.joinLibrary?()
        page.model.actions.addMac()
        page.model.actions.continueAdd()
        await settle(b)
        XCTAssertNil(page.add)
        XCTAssertEqual(page.join?.stage, stage)
        XCTAssertEqual(b.enrollment.state, .idle)
        page.model.joinActions.cancel()
        try await until("the pairing is over") { self.b.devices.syncPairing == nil }
        page.model.actions.addMac()
        try await until("the other one is open") { page.add != nil }
        page.model.actions.joinLibrary?()
        XCTAssertNil(page.join)
        page.model.addActions.cancel()
    }

    // MARK: The group

    /// Both buttons are on at once, and a new sheet settles the cancelled join first. Closing it meanwhile begins nothing.
    func testACancelledJoinIsSettledForAnotherOne() async throws {
        try await beginCancelled()
        let page = try await open()
        XCTAssertTrue(page.join(.cancelled))
        XCTAssertEqual(page.rows.last, startRow)
        XCTAssertFalse(join.isWatched)
        page.model.actions.joinLibrary?()
        let hold = b.hold(.scanZone, ignoringCancel: true), earlier = join.pairing
        page.model.joinActions.open(SyncScreenStates.link(expiresAt: b.mac.clock.now() + 60).text)
        await hold.reached()
        XCTAssertEqual(page.join, SyncJoinValues(stage: .connecting), "the earlier one's phase says nothing here")
        page.model.joinActions.cancel()
        XCTAssertNil(page.join)
        await hold.release()
        await settle(b)
        XCTAssertTrue(join.pairing === earlier, "nothing began")
        XCTAssertNil(b.devices.syncPairing)
        try await confirm(page)
        XCTAssertEqual(b.script.authenticationReasons.filter { $0 == "join a synced library" }.count, 2)
    }

    func testAJoinIsCancelledFromTheGroup() async throws {
        for isAdded in [false, true] {
            let name = "added: \(isAdded)"
            try await beginWaiting()
            let page = try await open()
            if isAdded { try await add() }
            let step = isAdded ? SyncJoinStep.planReady(addedBy: "A") : .waiting(.add)
            try await passUntil(page, step)
            XCTAssertEqual(join.isWatched, !isAdded, "a plan waits for the person")
            b.script.authenticationResults = [.cancelled, .failed]
            b.script.duringAuthentication = { await page.model.cancelBegun() }
            await page.model.cancelBegun()
            XCTAssertNil(page.window.errorMessage, name)
            await page.model.cancelBegun()
            XCTAssertEqual(page.window.errorMessage, "That didn't work. Try again.", name)
            XCTAssertTrue(page.join(step), name)
            page.window.errorMessage = nil
            if isAdded { b.mac.transport.failNext(.send, with: .networkUnavailable) }
            page.model.actions.cancelBegun()
            if isAdded {
                try await until("B has to leave") { page.join(.leaving, stop: .iCloud) }
                XCTAssertEqual(page.rows.last, row("Cancelling…", stop: .iCloud, .none))
                XCTAssertFalse(join.isWatched, "nothing is waited for")
                try await pass(60)
                try await until("B has left") { page.values.state == .ended(.left) }
            } else {
                try await until("it is as if it had never begun") { page.join(.cancelled) }
            }
            XCTAssertEqual(b.script.authenticationReasons.count, 4, "one press, one prompt: \(name)")
            XCTAssertEqual(page.rows.count, 2, name)
            XCTAssertEqual(page.rows.last, startRow, name)
            XCTAssertNil(page.window.errorMessage, name)
        }
    }

    /// The person sees it wait, so B asks more often, and no longer than that.
    func testItAsksMoreOftenWhileThePageShowsTheWait() async throws {
        try await beginWaiting()
        XCTAssertFalse(join.isWatched)
        let page = try await open()
        XCTAssertTrue(join.isWatched)
        let count = requests
        try await rest()
        try await pass(60)
        XCTAssertGreaterThanOrEqual(requests, count + 6)
        page.model.pageClosed()
        XCTAssertFalse(join.isWatched)
        try await relaunch()
        XCTAssertFalse(join.isWatched, "nobody has opened Settings")
        let later = try await open()
        XCTAssertTrue(later.join(.waiting(.add)), "a relaunch changes nothing")
        XCTAssertEqual(later.rows.last, row("Waiting for the other Mac", .cancel))
        XCTAssertNil(later.join)
        XCTAssertTrue(join.isWatched)
    }

    func testALibraryThatIsGoneIsSaid() async throws {
        try await beginWaiting()
        let page = try await open()
        try await add()
        try await passUntil(page, .planReady(addedBy: "A"))
        server.deleteZone(Mac.libraryID)
        try await passUntil(page, .waiting(.library), stop: .libraryGone)
        XCTAssertEqual(page.rows.last, row("Getting the library…", stop: .libraryGone, .cancel))
        page.model.actions.cancelBegun()
        try await until("nothing is left") { page.values.state == .noLibrary && page.rows.last == self.startRow }
    }

    // MARK: Another account

    /// Each try turns the services to `waiting` and back. The group keeps the row with **Cancel**, and says why itself.
    func testAnotherAccountKeepsWhatHasBegun() async throws {
        try await beginWaiting()
        let page = try await open()
        b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await b.devices.accountMayHaveChanged()
        try await rest()
        let waiting = row("Waiting for the other Mac", stop: .otherAccount, .cancel)
        try await until("the group says why") { page.rows.last == waiting }
        try await assertItStaysUnfinished(page) { XCTAssertEqual(page.rows.last, waiting) }

        // A founding too, and a Mac that has not opened its page before.
        try await closeServices()
        try await startOver()
        let founder = services(on: try mac("C"))
        try founder.mac.storeIdentity()
        _ = try founder.mac.vault.beginSyncFounding(libraryID: Mac.libraryID, as: founder.mac.member, allowRemote: true, userRecordName: Mac.account)
        founder.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await founder.launch()
        try await until("it is unfinished") { founder.state == .unfinished }
        let other = try SyncTestPage(founder)
        pages.append(other)
        other.model.pageOpened(in: other.window)
        try await until("the page has read") { other.values.state == .unfinished }
        try await assertItStaysUnfinished(other) {}
    }

    private func assertItStaysUnfinished(_ page: SyncTestPage, line: UInt = #line, _ check: () -> Void) async throws {
        do {
            try await page.mac.sync.withCoordinator { _ in }
            XCTFail("sync runs under another account", line: line)
        } catch let error as SyncUnavailable { XCTAssertEqual(error.state, .waiting(.accountChanged), line: line) }
        XCTAssertEqual(page.mac.state, .waiting(.accountChanged), line: line)
        XCTAssertEqual(page.values.state, .unfinished, line: line)
        check()
        try await until("it is unfinished again", line: line) { page.mac.state == .unfinished }
        XCTAssertEqual(page.values.state, .unfinished, line: line)
    }

    // MARK: The other Mac did not add this one

    private let declined = SyncSettingsPresentation.Row.notice("“A” didn't add this Mac.", .declined)

    /// The group says it until **Dismiss**, also after a relaunch. Then another join can begin, and a founding.
    func testAJoinWithoutAnAddIsToldUntilItIsDismissed() async throws {
        for founds in [false, true] {
            try await beginWaiting()
            let page = try await open()
            try await passToDeadline(5 * 60)
            try await until("the group says so") { page.rows.first == self.declined }
            XCTAssertEqual(page.rows.last, startRow)
            XCTAssertNil(page.join)
            page.model.pageClosed()
            try await relaunch()
            let later = try await open()
            XCTAssertEqual(later.rows.first, declined)
            later.model.actions.dismiss(.declined)
            try await until("the dismissal needs the management session") { later.window.errorMessage != nil }
            XCTAssertEqual(later.rows.first, declined)
            later.window.errorMessage = nil
            try manage()
            later.model.actions.dismiss(.declined)
            try await until("it is gone") { later.rows.count == 2 && later.rows.last == self.startRow }
            XCTAssertNil(later.window.errorMessage)
            later.model.pageClosed()
            try await relaunch()
            try manage()
            let last = try await open()
            XCTAssertEqual(last.rows.count, 2, "for good")
            if founds {
                last.model.actions.addMac()
                try await until("there is a link") { if case .showingLink? = last.phase { true } else { false } }
                await last.model.cancelAdd()
            } else { try await confirm(last) }
        }
    }

    /// A sheet that is open says it instead, once, and it is told also when the other Mac cancels.
    func testAnOpenSheetSaysThatThisMacWasNotAdded() async throws {
        for cancels in [false, true] {
            try await start()
            let page = try await open()
            try await confirm(page)
            if cancels {
                await enrollment.memberSide.cancel()
                try await pass(5 * 60)
            } else { try await passToDeadline(5 * 60) }
            try await until("the sheet says so") { page.join == SyncJoinValues(stage: .declined(by: "A")) }
            XCTAssertEqual(try b.mac.vault.syncMembers().declinedBy, "A")
            page.model.joinActions.close()
            try await until("it is not said again") { page.join == nil && page.rows.count == 2 }
            XCTAssertNil(try b.mac.vault.syncMembers().declinedBy)
            XCTAssertNil(page.window.errorMessage)

            // Only the person dismisses it, not what closes the sheet for them.
            try await confirm(page)
            try await passToDeadline(5 * 60)
            try await until("the sheet says so") { page.join == SyncJoinValues(stage: .declined(by: "A")) }
            page.window.hasManagementSession = false
            try await until("the sheet is closed") { page.join == nil }
            await settle(b)
            XCTAssertEqual(try b.mac.vault.syncMembers().declinedBy, "A")
        }
    }

    func testAJoinThatThePersonCancelledSaysNothing() async throws {
        try await beginWaiting()
        let page = try await open()
        await page.model.cancelBegun()
        try await until("it is cancelled") { page.join(.cancelled) }
        try await passToDeadline(5 * 60)
        try await until("nothing is left") { page.values.state == .noLibrary }
        await settle(b)
        XCTAssertEqual(page.rows.count, 2)
        XCTAssertEqual(page.rows.last, startRow)
        XCTAssertNil(page.values.declinedBy)
        XCTAssertNil(try b.mac.vault.syncBinding())
    }

    // MARK: What goes wrong

    func testWhatStopsAJoin() {
        let cases: [(SyncJoinObstacle, SyncStop?)] = [
            (.unavailable(.waiting(.accountChanged)), .otherAccount), (.unavailable(.waiting(.noAccount)), .iCloud),
            (.unavailable(.unreadable), .iCloud), (.needsUpdate, .needsNewerVersion), (.libraryGone, .libraryGone),
            (.failed(.notResponding), .notResponding), (.failed(.quotaExceeded), .storageFull), (.failed(.networkUnavailable), .iCloud),
            (.failed(.other), .iCloud), (.forkOpen([]), nil), (.mergeFailed, nil),
        ]
        for (obstacle, stop) in cases { XCTAssertEqual(SyncStop(obstacle), stop, "\(obstacle)") }
    }
}

private extension SyncTestPage {
    var join: SyncJoinValues? { model.joinValues }
    /// The group says that this Mac's join is there, and nothing else has begun.
    func join(_ step: SyncJoinStep, stop: SyncStop? = nil) -> Bool { values.begun == SyncBegun(step: .joining(step), stop: stop) }
}
