import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

extension SyncTestPage {
    /// What the group says in place of the status while the library is gone.
    var gone: [String]? {
        for case .libraryGone(let lines, _) in rows { return lines.map(\.text) }
        return nil
    }

    func groupButton(_ title: String) -> SyncGroupButton? { rows.flatMap(\.libraryButtons).first { $0.title == title } }
}

/// **Start Over…**, from its button to the end. A shares a library with C that is gone from iCloud. The deletion of a library is
/// in `SyncSettingsViewModelTests+DeleteLibrary.swift`.
extension SyncSettingsViewModelTests {
    private static let asksToStartOver = SyncQuestion(subject: .startOver)
    private static let startsOver = SyncQuestion(subject: .startOver, isRunning: true, isAuthenticating: true)
    private static let startOverSentence = "This starts a new synced library from this Mac. Your other Macs have to join again."
    private static let startOverReason = "start a new synced library"

    /// C and A change the same credential, and nobody decides between the two.
    func makeUndecided(_ a: SyncServicesMac, _ c: Mac, line: UInt = #line) async throws {
        try await c.sync()
        try c.change("SYNTHETIC-A", to: "synthetic-c")
        try await c.sync()
        try a.mac.change("SYNTHETIC-A", to: "synthetic-a")
        try await until("nobody has decided", line: line) { try a.mac.vault.syncConflicts().count == 1 }
        try await quiet(a, "A has said so", line: line)
    }

    private func openGone(undecided: Bool = false, line: UInt = #line) async throws -> (a: SyncServicesMac, page: SyncTestPage) {
        let (a, page, others) = try await openLibrary(["C"], line: line)
        if undecided { try await makeUndecided(a, others[0], line: line) }
        server.deleteZone(Mac.libraryID)
        a.devices.screenDidUnlockOrWake()
        try await until("the library is gone", line: line) { page.gone != nil }
        try await quiet(a, "nothing goes on", line: line)
        return (a, page)
    }

    private func ask(_ page: SyncTestPage, _ failure: SyncFailure? = nil, line: UInt = #line) async throws {
        page.model.perform(.startOver)
        try await until("the question is there", line: line) { page.question == SyncQuestion(subject: .startOver, failure: failure) }
    }

    /// The new library has this Mac alone, with everything it had, and `prompts` were needed.
    private func assertItHasStartedOver(_ a: SyncServicesMac, _ page: SyncTestPage, _ own: [String], prompts: Int = 1, _ name: String = "",
                                        line: UInt = #line) async throws {
        try await until("this Mac is a member: \(name)", line: line) { a.isRunning && page.members == ["Synthetic Mac"] && page.values.begun == nil }
        XCTAssertNotEqual(try a.mac.vault.syncBinding()?.libraryID, Mac.libraryID.rawValue, name, line: line)
        XCTAssertNil(page.question, name, line: line)
        XCTAssertEqual(try a.mac.credentials, own, name, line: line)
        XCTAssertEqual(try a.mac.vault.syncDecisionsEnding(), 0, name, line: line)
        XCTAssertEqual(a.script.authenticationReasons, .init(repeating: Self.startOverReason, count: prompts), name, line: line)
        XCTAssertNil(page.window.errorMessage, name, line: line)
    }

    /// Nothing has changed: the library is still gone, and the question can be asked again.
    private func assertNothingHasBegun(_ a: SyncServicesMac, _ page: SyncTestPage, _ binding: Data?, _ name: String, line: UInt = #line) async throws {
        await settle(a)
        XCTAssertNil(page.question, name, line: line)
        XCTAssertNotNil(page.gone, name, line: line)
        XCTAssertEqual(page.groupButton("Start Over…")?.isEnabled, true, name, line: line)
        XCTAssertEqual(try a.mac.vault.syncBinding()?.id, binding, name, line: line)
        XCTAssertEqual(server.libraries, [], name, line: line)
        XCTAssertNil(page.window.errorMessage, name, line: line)
    }

    // MARK: From the button to the end

    func testThisMacStartsOverFromTheButtonToTheEnd() async throws {
        for undecided in [false, true] {
            let (a, page) = try await openGone(undecided: undecided), own = try a.mac.credentials, name = "undecided: \(undecided)"
            XCTAssertEqual(page.gone?.first, "The synced library is gone from iCloud.", name)
            page.model.actions.perform(.startOver)
            page.model.actions.perform(.startOver)
            XCTAssertNil(page.question, "the number is still being read: \(name)")
            try await until("the question is there: \(name)") { page.question == Self.asksToStartOver }
            XCTAssertEqual(page.questionRow?.text, Self.startOverSentence + (undecided ? "\n1 undecided change will be lost." : ""), name)
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Start Over"], name)
            page.model.perform(.startOver)
            XCTAssertEqual(page.question, Self.asksToStartOver, "it is there already: \(name)")
            page.model.perform(.cancel)
            XCTAssertNil(page.question, name)
            page.model.perform(.confirm)
            await settle(a)
            XCTAssertEqual(a.prompts, 0, "nobody was asked anything: \(name)")

            try await ask(page)
            let text = page.questionRow?.text
            a.script.duringAuthentication = {
                XCTAssertEqual(page.question, Self.startsOver, name)
                XCTAssertEqual(page.questionRow?.text, text, "the number stays: \(name)")
                XCTAssertEqual(page.questionRow?.buttons, ["Cancel"], name)
                page.model.perform(.confirm)
                page.model.perform(.startOver)
                page.model.perform(.leave)
                page.model.actions.joinLibrary?()
                XCTAssertEqual(page.question, Self.startsOver, "one thing at a time: \(name)")
                XCTAssertNil(page.join, name)
            }
            var hold: InMemorySyncTransport.Hold?
            a.prepare { hold = $0.holdNext(.send, at: .request) }
            page.model.perform(.confirm)
            page.model.perform(.confirm)
            try await until("the Found is on its way: \(name)") { hold != nil }
            await hold?.reached()
            XCTAssertNil(page.question, "the founding has the row: \(name)")
            try await until("the row is there: \(name)") { page.values.begun == Self.founding(isRunning: true) }
            XCTAssertEqual(page.members, [], name)
            await hold?.release()
            try await assertItHasStartedOver(a, page, own, name)
            try await until("a key is offered: \(name)") { page.keyRow?.buttons == ["Later", "Create…"] }
            XCTAssertNil(page.model.libraryStep, name)
        }
    }

    private func openWithDecisions(_ a: SyncServicesMac, line: UInt = #line) async throws -> SyncTestPage {
        let page = try SyncTestPage(a, decisions: .vault(a.mac.vault))
        page.model.pageOpened(in: page.window)
        await page.window.syncDecisions.refreshed()
        try await until("the page has read", line: line) { page.values.state != .undetermined }
        XCTAssertEqual(page.values.decisions.conflicts.count, 1, line: line)
        return page
    }

    /// The person decides the conflict beside the question, or the answer gets there before the window hears of it.
    func testAConflictIsDecidedUnderStartOver() async throws {
        for inWindow in [true, false] {
            let (a, first) = try await openGone(undecided: true)
            first.model.pageClosed()
            let page = try await openWithDecisions(a), decisions = page.window.syncDecisions
            defer { page.model.pageClosed() }
            try await ask(page)
            XCTAssertEqual(page.questionRow?.text, "\(Self.startOverSentence)\n1 undecided change will be lost.")
            if inWindow {
                page.model.actions.decide(try XCTUnwrap(page.values.decisions.rows().first))
                try await until("Choose has read both sides") { decisions.sheet != nil && decisions.sheet?.work == nil }
                decisions.resolve(.keepThisMacs)
                try await until("the conflict is decided") { decisions.sheet == nil && decisions.decisions.conflicts.isEmpty }
            } else {
                let conflict = try XCTUnwrap(decisions.decisions.conflicts.first)
                try SyncDecisionCalls.vault(a.mac.vault).resolve(conflict, .keepThisMacs, .allow)
                page.model.perform(.confirm)
            }
            try await until("the question has the new number") {
                page.question == Self.asksToStartOver && page.questionRow?.text == Self.startOverSentence
            }
            XCTAssertEqual(try a.mac.vault.syncBinding()?.libraryID, Mac.libraryID.rawValue)
            XCTAssertEqual(a.prompts, 0)
            XCTAssertTrue(server.libraries.isEmpty)
            let own = try a.mac.credentials
            page.model.perform(.confirm)
            try await assertItHasStartedOver(a, page, own)
        }
    }

    /// The consent has to name what is lost, so nothing is founded before the person has seen it.
    func testANumberThatCannotBeRead() async throws {
        let (a, page) = try await openGone(undecided: true), own = try a.mac.credentials, unread = SyncQuestion(subject: .startOver, failure: .other)
        // A status that is still being read would not find the table either, and then no library is gone.
        try await a.sync.withCoordinator { _ in }
        try a.mac.execute("ALTER TABLE sync_held RENAME TO synthetic")
        try await ask(page, .other)
        XCTAssertEqual(page.questionRow?.text, "\(Self.startOverSentence)\nThat didn't work. Try again.")
        page.model.perform(.confirm)
        XCTAssertEqual(page.question?.isRunning, true)
        XCTAssertNil(page.question?.failure)
        page.model.perform(.confirm)
        try await until("it says so again") { page.question == unread }
        try a.mac.execute("ALTER TABLE synthetic RENAME TO sync_held")
        page.model.perform(.confirm)
        try await until("the number is there") { page.question == Self.asksToStartOver }
        XCTAssertEqual(page.questionRow?.text, "\(Self.startOverSentence)\n1 undecided change will be lost.")
        // This time the read fails only once the person has answered.
        try a.mac.execute("ALTER TABLE sync_held RENAME TO synthetic")
        page.model.perform(.confirm)
        try await until("nothing begins without the number") { page.question == unread }
        XCTAssertEqual(a.prompts, 0)
        try a.mac.execute("ALTER TABLE synthetic RENAME TO sync_held")
        page.model.perform(.confirm)
        try await until("it asks again") { page.question == Self.asksToStartOver }
        await settle(a)
        XCTAssertEqual(page.question, Self.asksToStartOver, "the person has yet to answer")
        XCTAssertEqual(a.prompts, 0)
        page.model.perform(.confirm)
        try await assertItHasStartedOver(a, page, own)
    }

    func testStartOverRemainsOfferedAfterAnOfflineFetchOfAGoneLibrary() async throws {
        let (a, page) = try await openGone()
        a.mac.transport.failNext(.fetch, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) {
            try await a.sync.withCoordinator { try await $0.refresh() }
        }
        a.sync.readStatusAgain()
        try await quiet(a, "the status has been read")
        XCTAssertEqual(a.status?.fetchFailure, .zoneMissing)
        XCTAssertEqual(page.groupButton("Start Over…")?.isEnabled, true)
    }

    func testStoppedStartOverAsksAgainAfterTheManagementSessionReopens() async throws {
        let (a, page) = try await openGone(), own = try a.mac.credentials
        a.prepare { $0.failNext(.createZone, with: .networkUnavailable) }
        try await ask(page)
        page.model.perform(.confirm)
        try await until("the founding waits") { page.values.begun == Self.founding(.iCloud) }
        XCTAssertEqual(a.script.authenticationReasons, [Self.startOverReason])

        a.mac.vault.endManagementSession()
        page.window.hasManagementSession = false
        await settle(a)
        try a.mac.vault.beginManagementSession(using: .accepted)
        page.window.hasManagementSession = true
        a.mac.clock.advance(by: SyncTransportWait.standard)
        await page.model.continueBegun()
        try await assertItHasStartedOver(a, page, own, prompts: 2)
    }

    // MARK: Ways out

    /// Until its founding stands, any way out leaves everything as it was, also if the system says yes at that moment.
    func testEveryWayOutOfAStartOver() async throws {
        let (a, page) = try await openGone(), binding = try a.mac.vault.syncBinding()?.id
        let ways: [(name: String, leave: () -> Void, comeBack: () -> Void)] = [
            ("Cancel", { page.model.perform(.cancel) }, {}),
            ("the page", { page.model.pageClosed() }, { page.model.pageOpened(in: page.window) }),
            ("the session", { page.window.hasManagementSession = false }, { page.window.hasManagementSession = true }),
        ]
        for (way, leave, comeBack) in ways {
            // While the number is read there is nothing yet to cancel.
            if way != "Cancel" {
                page.model.perform(.startOver)
                leave()
                for _ in 0..<200 where page.model.libraryStep != nil { await Task.yield() }
                comeBack()
                try await assertNothingHasBegun(a, page, binding, "reading, \(way)")
            }
            try await ask(page)
            leave()
            try await until("the question closes: \(way)") { page.question == nil }
            comeBack()
            try await assertNothingHasBegun(a, page, binding, "asked, \(way)")

            try await ask(page)
            let prompts = a.prompts
            if way != "the session" {
                page.model.perform(.confirm)
                leave()
                comeBack()
                try await assertNothingHasBegun(a, page, binding, "at once, \(way)")
                XCTAssertEqual(a.prompts, prompts, "the system was not asked: \(way)")
                try await ask(page)
            }
            var isCancelled = false
            a.script.duringAuthentication = {
                leave()
                for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
                isCancelled = Task.isCancelled
            }
            page.model.perform(.confirm)
            try await until("the prompt is closed: \(way)") { isCancelled }
            a.script.duringAuthentication = nil
            comeBack()
            try await assertNothingHasBegun(a, page, binding, "the system asks, \(way)")
            XCTAssertEqual(a.prompts, prompts + 1, way)
            XCTAssertEqual(page.model.startOverState, .idle, way)
        }
    }

    /// Whatever else opens takes its place, also while the number is read.
    func testAnotherQuestionTakesThePlaceOfAStartOver() async throws {
        let (a, page) = try await openGone()
        for isRead in [false, true] {
            if isRead { try await ask(page) } else { page.model.perform(.startOver) }
            let earlier = try XCTUnwrap(page.model.libraryStep)
            page.model.perform(.leave)
            await earlier.call?.value
            XCTAssertEqual(earlier.isAsked, isRead, "a late read no longer asks")
            await settle(a)
            XCTAssertEqual(page.question, SyncQuestion(subject: .leave(.asked)), "read: \(isRead)")
            page.model.perform(.cancel)
            XCTAssertNil(page.question, "read: \(isRead)")
        }
        XCTAssertEqual(a.prompts, 0)
    }

    func testAPromptThatStartsNothing() async throws {
        let (a, page) = try await openGone(), own = try a.mac.credentials
        a.script.authenticationResults = [.cancelled, .failed]
        try await ask(page)
        for failure in [SyncFailure.authenticationCancelled, .authenticationFailed] {
            page.model.perform(.confirm)
            try await until("it says why") { page.question == SyncQuestion(subject: .startOver, failure: failure) }
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Start Over"])
        }
        page.model.perform(.confirm)
        XCTAssertEqual(page.question, Self.startsOver, "the last failure is no news any more")
        try await assertItHasStartedOver(a, page, own, prompts: 3)
    }

    /// Another account is signed in while the system asks. The question has lost its row by then, and the group says why.
    func testAnotherAccountUnderThePromptOfAStartOver() async throws {
        let (a, page) = try await openGone(), binding = try a.mac.vault.syncBinding()?.id
        try await ask(page)
        a.script.duringAuthentication = {
            a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            await a.devices.accountMayHaveChanged()
            try? await self.until("sync has stopped") { a.state == .waiting(.accountChanged) }
        }
        page.model.perform(.confirm)
        try await until("the question closes") { page.question == nil && page.model.libraryStep == nil }
        XCTAssertEqual(page.values.state, .waiting(.accountChanged))
        XCTAssertEqual(try a.mac.vault.syncBinding()?.id, binding)
        XCTAssertEqual(a.prompts, 1)
    }

    func testTheLibraryComesBackDuringTheStartOverPrompt() async throws {
        let (a, page) = try await openGone(), binding = try a.mac.vault.syncBinding()?.id
        try await ask(page)
        a.script.duringAuthentication = {
            self.server.createZone(Mac.libraryID)
            try? await self.wakeAfterFetch(a)
            try? await self.until("the library is back") { a.sync.goneBinding == nil }
            await self.settle(a)
        }
        page.model.perform(.confirm)
        try await until("the prompt ends") { a.prompts == 1 && page.model.libraryStep?.call == nil }
        XCTAssertNil(page.gone)
        XCTAssertNil(page.question)
        XCTAssertEqual(try a.mac.vault.syncBinding()?.id, binding)
    }

    /// The library is there again, so there is nothing to start over from.
    func testALibraryThatComesBack() async throws {
        for step in ["asked", "answered", "read"] {
            let (a, page) = try await openGone(), binding = try a.mac.vault.syncBinding()?.id, name = step
            if step != "read" { try await ask(page) }
            server.createZone(Mac.libraryID)
            a.devices.screenDidUnlockOrWake()
            try await until("the group shows the library: \(name)") { a.sync.goneBinding == nil }
            switch step {
            case "answered": page.model.perform(.confirm)
            case "read":
                await settle(a)
                page.model.perform(.startOver)
                await page.model.libraryStep?.call?.value
                XCTAssertNil(page.question, "a late count cannot reopen Start Over")
            default: break
            }
            try await until("the question closes: \(name)") { page.question == nil && page.model.libraryStep == nil }
            XCTAssertNil(page.gone, name)
            XCTAssertEqual(try a.mac.vault.syncBinding()?.id, binding, name)
            XCTAssertEqual(a.prompts, 0, name)
        }
    }

    func testTheVaultsSessionEndsUnderTheQuestionOfAStartOver() async throws {
        let (a, page) = try await openGone(), binding = try a.mac.vault.syncBinding()?.id
        try await ask(page)
        a.mac.vault.endManagementSession()
        page.model.perform(.confirm)
        XCTAssertNil(page.question)
        XCTAssertFalse(page.window.hasManagementSession, "the page locks")
        XCTAssertEqual(try a.mac.vault.syncBinding()?.id, binding)
        XCTAssertEqual(a.prompts, 0)
    }

    // MARK: Once its founding stands

    /// It goes on under the same consent, whatever the person did with the page meanwhile, and asks again only if the App has quit
    /// before CloudKit had the Found. Given up, it leaves this Mac in no library, unless the new one is in iCloud by then.
    func testAStartOverThatStops() async throws {
        for isSaved in [false, true] {
            for relaunches in [false, true] {
                for givesUp in [false, true] {
                    let name = "saved: \(isSaved), relaunched: \(relaunches), given up: \(givesUp)"
                    var (a, page) = try await openGone(undecided: true)
                    let own = try a.mac.credentials, stop = isSaved ? nil : SyncStop.iCloud
                    a.prepare { isSaved ? $0.failNext(.send, with: .other, after: 1) : $0.failNext(.createZone, with: .networkUnavailable) }
                    try await ask(page)
                    page.model.perform(.confirm)
                    try await until("the founding stands: \(name)") { page.values.begun == Self.founding(stop) }
                    XCTAssertNil(page.question, name)
                    page.model.pageClosed()
                    if relaunches { try await relaunch(a) }
                    if givesUp && !isSaved { page = try await openWithDecisions(a) }
                    else if relaunches { page = try await open(a) }
                    else { page.model.pageOpened(in: page.window) }
                    defer { page.model.pageClosed() }
                    try await until("it still stands: \(name)") { page.values.begun == Self.founding(relaunches ? nil : stop) }
                    a.mac.clock.advance(by: SyncTransportWait.standard)
                    if givesUp {
                        page.model.actions.cancelBegun()
                        page.model.actions.cancelBegun()
                    } else {
                        page.model.actions.continueAdd()
                        page.model.actions.continueAdd()
                    }
                    guard givesUp, !isSaved else {
                        try await assertItHasStartedOver(a, page, own, prompts: relaunches && !isSaved ? 2 : 1, name)
                        continue
                    }
                    try await until("it is in no library: \(name)") { page.values.state == .noLibrary && page.values.begun == nil }
                    await page.window.syncDecisions.refreshed()
                    XCTAssertTrue(page.rows.contains { if case .start(isEnabled: true, _) = $0 { true } else { false } }, name)
                    XCTAssertEqual(try a.mac.vault.syncDecisionsEnding(), 1, name)
                    XCTAssertEqual(page.values.decisions.conflicts.count, 1, name)
                    guard case .decisions(let rows)? = page.rows.last else { return XCTFail(name) }
                    XCTAssertEqual(rows.map(\.buttonTitle), ["Choose…"], name)
                    XCTAssertNil(try a.mac.vault.syncBinding(), name)
                    XCTAssertEqual(try a.mac.credentials, own, name)
                    XCTAssertEqual(a.prompts, 1, name)
                    XCTAssertNil(page.window.errorMessage, name)
                }
            }
        }
    }

    /// The end of the page ends nothing any more. The next visit shows where it is.
    func testAStartOverGoesOnWithoutThePage() async throws {
        let (a, page) = try await openGone(), own = try a.mac.credentials
        var hold: InMemorySyncTransport.Hold?
        a.prepare { hold = $0.holdNext(.send, at: .request) }
        try await ask(page)
        page.model.perform(.confirm)
        try await until("the Found is on its way") { hold != nil }
        await hold?.reached()
        page.model.pageClosed()
        await hold?.release()
        try await until("the library is there") { page.model.startOverState == .founded }
        page.model.pageOpened(in: page.window)
        try await assertItHasStartedOver(a, page, own)
    }

    // MARK: A Remove that a quit has cut off

    /// The new key has gone with the App, so nobody was removed. The Mac's row says so until **Remove…** is pressed again.
    func testARemoveWithReplaceThatAQuitHasCutOff() async throws {
        let (a, first, others) = try await openLibrary(["C", "D"], keyOf: "D")
        try await openRemove(first, others[0])
        answer(first, .replace)
        let hold = a.hold(.send, at: .request), before = statements
        first.removing.remove()
        await hold.reached()
        // The old request must not see the next session and cancel the Remove.
        let flow = try XCTUnwrap(a.devices.syncRecoveryKeys?.open)
        await a.quit()
        try await until("the old request has returned") { flow.phase != .working }
        try await relaunch(a)
        let page = try await open(a)
        try await until("the row says it") { page.member("C")?.failure == SyncFailure.other.notice }
        XCTAssertEqual(page.member("C")?.failure?.text, "That didn't work. Try again.")
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        try await quiet(a, "A has read")
        XCTAssertEqual(page.member("C")?.failure, SyncFailure.other.notice, "it waits for the person")
        XCTAssertEqual(statements, before)
        try await openRemove(page, others[0])
        page.removing.cancel()
        try await quiet(a, "the sheet is closed")
        XCTAssertNil(page.member("C")?.failure)
        XCTAssertEqual(page.members, ["A", "C", "D"])
    }

    // MARK: Words

    func testWhyALibraryWasNotDeletedOrFounded() {
        let cases: [(SyncLibraryObstacle, SyncFailure?)] = [
            (.notGone, nil), (.unavailable(.waiting(.accountChanged)), .stopped(.otherAccount)),
            (.unavailable(.waiting(.noAccount)), .refused(.device(.accountUnavailable(.noAccount)))), (.unavailable(.unreadable), .refused(.unreadable)),
            (.unavailable(.noLibrary), .other), (.failed(.networkUnavailable), Self.offline), (.failed(.notResponding), .stopped(.notResponding)),
            (.failed(.quotaExceeded), .stopped(.storageFull)), (.failed(.zoneMissing), .stopped(.libraryGone)), (.failed(.other), .other),
        ]
        for (obstacle, failure) in cases { XCTAssertEqual(SyncFailure(obstacle), failure, "\(obstacle)") }
        XCTAssertEqual(SyncFailure(SyncRemovalObstacle.interrupted), .other)
    }
}
