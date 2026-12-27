import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

extension SyncTestPage {
    /// The question that the person has opened, as the group draws it: its text and its buttons that are on.
    var questionRow: (text: String, buttons: [String])? {
        for case .question(let text, let buttons) in rows where buttons.contains(where: { $0.action == .cancel }) {
            return (text, buttons.filter(\.isEnabled).map(\.title))
        }
        return nil
    }
    var leaving: SyncLeavingState { model.leavingState }
}

/// **Leave Sync…**, from its button to the end. A leaves a library in which C stays. The ways out of the question are in
/// `SyncSettingsViewModelTests+LeaveStops.swift`.
extension SyncSettingsViewModelTests {
    static let asked = SyncQuestion(subject: .leave(.asked)), leaves = SyncQuestion(subject: .leave(.asked), isRunning: true)
    static let didNotLeave = SyncQuestion(subject: .leave(.failed), failure: offline)

    static func unsent(_ names: [String], count: Int = 1, isRunning: Bool = false) -> SyncQuestion {
        SyncQuestion(subject: .leave(.unsent(names, count: count)), isRunning: isRunning)
    }

    func leave(_ page: SyncTestPage) {
        page.model.perform(.leave)
        page.model.perform(.confirm)
    }

    /// CloudKit refuses a new credential of A, which presses **Leave** and is told so.
    func leaveWithUnsent(_ a: SyncServicesMac, _ page: SyncTestPage, line: UInt = #line) async throws {
        a.log.onSend { $0.hasItem ? .init(error: .tooLarge, isSaved: false) : nil }
        try a.mac.create("SYNTHETIC-NEW")
        page.window.reloadCredentials()
        try await until("it is not synced", line: line) { a.status?.notSynced.count == 1 }
        leave(page)
        try await until("it says what waits", line: line) { page.question == Self.unsent(["SYNTHETIC-NEW"]) }
    }

    /// The Leave of A does not get through.
    func leaveInVain(_ a: SyncServicesMac, _ page: SyncTestPage, line: UInt = #line) async throws {
        a.log.onSend { $0.hasStatement ? .init(error: .networkUnavailable, isSaved: false) : nil }
        leave(page)
        try await until("it says why", line: line) { page.question == Self.didNotLeave }
    }

    /// It has left, and C sees that, or it has ended here only.
    func assertItHasLeft(_ a: SyncServicesMac, _ page: SyncTestPage, _ c: Mac, says: Bool = true, prompts: Int = 1, _ name: String = "",
                         line: UInt = #line) async throws {
        try await until("it has left: \(name)", line: line) { page.values.state == .ended(.left) && page.question == nil && page.leaving == .idle }
        XCTAssertEqual(page.canStart, true, name, line: line)
        XCTAssertEqual(a.script.authenticationReasons, .init(repeating: "leave sync", count: prompts), name, line: line)
        try await c.coordinator.refresh()
        let chain = try await c.pass.chain
        XCTAssertEqual(chain.path.contains { $0.kind == .leave }, says, name, line: line)
        XCTAssertNil(page.window.errorMessage, name, line: line)
    }

    // MARK: From the button to the end

    func testThisMacLeavesFromTheButtonToTheEnd() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        page.model.actions.perform(.leave)
        page.model.actions.perform(.leave)
        XCTAssertEqual(page.question, Self.asked)
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Leave"])
        XCTAssertEqual(page.questionRow?.text, """
            This Mac keeps its credentials and stops syncing.
            Without a recovery key, a backup file is the only way back if every Mac is lost.
            """)
        page.model.perform(.cancel)
        XCTAssertNil(page.question)
        page.model.perform(.confirm)
        await settle(a)
        XCTAssertEqual(a.prompts, 0, "nobody was asked anything")

        page.model.perform(.leave)
        a.script.duringAuthentication = {
            await self.settle(a)
            XCTAssertEqual(page.question, Self.leaves)
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel"])
            page.model.perform(.confirm)
            page.model.perform(.leave)
            page.model.perform(.createRecoveryKey)
            XCTAssertNil(page.stage, "one thing at a time")
        }
        page.model.perform(.confirm)
        page.model.perform(.confirm)
        try await assertItHasLeft(a, page, others[0])
    }

    /// What has not arrived is named. The person leaves without it, and nothing else begins before they have said so.
    func testALeaveThatStillSends() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        try await leaveWithUnsent(a, page)
        XCTAssertEqual(page.questionRow?.text, "These may not have reached your other Macs: SYNTHETIC-NEW.")
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Leave Anyway"])
        page.model.perform(.createRecoveryKey)
        page.model.perform(.remove(try others[0].admission))
        await page.model.addMac()
        page.model.perform(.leaveHereOnly)
        page.model.perform(.confirm)
        XCTAssertNil(page.stage)
        XCTAssertNil(page.remove)
        XCTAssertNil(page.add)
        XCTAssertEqual(page.question, Self.unsent(["SYNTHETIC-NEW"]))
        a.log.onSend(nil)
        let hold = a.hold(.send, at: .request)
        page.model.perform(.leaveAnyway)
        page.model.perform(.leaveAnyway)
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.question, Self.unsent(["SYNTHETIC-NEW"], isRunning: true))
        guard page.leaving != .idle else { return }
        await hold.reached()
        XCTAssertEqual(page.question, Self.unsent(["SYNTHETIC-NEW"], isRunning: true), "the names stay where they were")
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel"])
        await hold.release()
        try await assertItHasLeft(a, page, others[0])
        XCTAssertTrue(try a.mac.credentials.contains("SYNTHETIC-NEW = synthetic-value, ask"))
    }

    func testARecycledCredentialIsNamedBeforeLeaving() async throws {
        let (a, page, _) = try await openLibrary(["C"])
        a.log.onSend { $0.hasItem ? .init(error: .tooLarge, isSaved: false) : nil }
        try a.mac.recycle("SYNTHETIC-A")
        page.window.reloadCredentials()
        leave(page)
        try await until("the person can leave anyway") { page.questionRow?.buttons == ["Cancel", "Leave Anyway"] }
        XCTAssertEqual(page.question, Self.unsent(["SYNTHETIC-A"]))
    }

    /// The upload arrives while the question stands, and the Leave goes by itself.
    func testAnUploadThatArrivesMeanwhile() async throws {
        let (a, page, others) = try await openLibrary(["C"]), hold = a.hold(.send, at: .request)
        try a.mac.create("SYNTHETIC-NEW")
        await hold.reached()
        leave(page)
        // The window has not read it yet, so nobody knows its name here.
        try await until("it says how much waits") { page.question == Self.unsent([]) }
        XCTAssertEqual(page.questionRow?.text, "1 change waiting to send")
        page.window.reloadCredentials()
        XCTAssertEqual(page.question, Self.unsent(["SYNTHETIC-NEW"]))
        await hold.release()
        try await assertItHasLeft(a, page, others[0])
    }

    /// A change that does not open counts, and nobody can say what it is about.
    func testAChangeThatDoesNotOpen() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        a.log.onSend { $0.hasItem ? .init(error: .tooLarge, isSaved: false) : nil }
        for name in ["SYNTHETIC-NEW", "SYNTHETIC-OTHER"] { try a.mac.create(name) }
        page.window.reloadCredentials()
        try await until("neither is synced") { a.status?.notSynced.count == 2 }
        let damaged = SyncRecordName.item(try a.mac.item("SYNTHETIC-OTHER")).text
        try a.mac.execute("UPDATE sync_outbound SET sealed = x'00' WHERE record_name = '\(damaged)'")
        leave(page)
        try await until("it counts") { page.question == Self.unsent(["SYNTHETIC-NEW"], count: 2) }
        XCTAssertEqual(page.questionRow?.text, "These may not have reached your other Macs: SYNTHETIC-NEW, …")
        a.log.onSend(nil)
        page.model.perform(.leaveAnyway)
        try await assertItHasLeft(a, page, others[0])
    }

    // MARK: What goes wrong

    func testAPromptThatDoesNotLeave() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        a.script.authenticationResults = [.cancelled, .failed]
        page.model.perform(.leave)
        for failure in [SyncFailure.authenticationCancelled, .authenticationFailed] {
            page.model.perform(.confirm)
            try await until("it says why") { page.question == SyncQuestion(subject: .leave(.asked), failure: failure) }
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Leave"])
            XCTAssertEqual(page.leaving, .idle)
        }
        page.model.perform(.confirm)
        XCTAssertEqual(page.question, Self.leaves, "the last failure is no news any more")
        try await assertItHasLeft(a, page, others[0], prompts: 3)
    }

    /// The Leave did not get through. **Try Again** asks nobody, and may fail again.
    func testALeaveThatIsTriedAgain() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        try await leaveInVain(a, page)
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Try Again", "Leave Anyway"])
        page.model.perform(.createRecoveryKey)
        XCTAssertNil(page.stage, "the Leave would go first")
        for isSent in [false, true] {
            a.mac.clock.advance(by: SyncTransportWait.standard)
            if isSent { a.log.onSend(nil) }
            page.model.perform(.confirm)
            page.model.perform(.confirm)
            XCTAssertEqual(page.question, Self.leaves)
            if !isSent { try await until("it says so again") { page.question == Self.didNotLeave } }
        }
        try await assertItHasLeft(a, page, others[0])
    }

    func testTryingAgainDoesNotRepeatLeaveAnyway() async throws {
        let (a, page, _) = try await openLibrary(["C"])
        defer { page.model.cancelLeave() }
        try await leaveWithUnsent(a, page)
        a.log.onSend { _ in .init(error: .networkUnavailable, isSaved: false) }
        page.model.perform(.leaveAnyway)
        try await until("the Leave stops") { page.question == Self.didNotLeave }
        await settle(a)
        page.model.perform(.confirm)
        XCTAssertEqual(page.question, Self.leaves, "the last list of unsent changes is out of date")
        try await until("it asks again") { page.question == Self.unsent(["SYNTHETIC-NEW"]) }
        page.model.perform(.cancel)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
    }

    /// Without another word to the others it ends here.
    func testALeaveThatEndsHereOnly() async throws {
        let (a, page, others) = try await openLibrary(["C"]), before = statements
        try await leaveInVain(a, page)
        // Nothing can be stored at first.
        try a.mac.execute("CREATE TRIGGER synthetic BEFORE INSERT ON sync_state BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
        page.model.perform(.leaveHereOnly)
        page.model.perform(.leaveHereOnly)
        XCTAssertEqual(page.question, SyncQuestion(subject: .leave(.failed), isRunning: true, failure: Self.offline))
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel"])
        try await until("it says why not") { page.question == SyncQuestion(subject: .leave(.failed), failure: .other) }
        try a.mac.execute("DROP TRIGGER synthetic")
        page.model.perform(.leaveHereOnly)
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.question, SyncQuestion(subject: .leave(.failed), isRunning: true, failure: .other))
        try await assertItHasLeft(a, page, others[0], says: false)
        XCTAssertEqual(statements, before)
    }

    /// iCloud is full by the time the head goes. Another try would come to the same.
    func testAStorageThatIsFullByThen() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        a.log.onSend { _ in .init(error: .quotaExceeded, isSaved: false) }
        leave(page)
        try await until("it says why") { page.question == SyncQuestion(subject: .leave(.failed), failure: .stopped(.storageFull)) }
        try await until("two answers are left") { page.questionRow?.buttons == ["Cancel", "Leave Anyway"] }
        page.model.perform(.leaveHereOnly)
        try await assertItHasLeft(a, page, others[0], says: false)
    }

    /// Where sync cannot go on, the question says what is left to do, and the answer ends it here at once.
    func testEachCauseOfAnEndHereOnly() async throws {
        let causes: [(cause: SyncLeaveCause, make: @MainActor (SyncServicesMac, Mac) async throws -> Void)] = [
            (.otherAccount, { a, _ in
                a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
                await a.devices.accountMayHaveChanged()
            }),
            (.noAccount, { a, _ in
                a.mac.backend.accountState = .noAccount
                await a.devices.accountMayHaveChanged()
            }),
            (.storageFull, { a, _ in
                a.log.onSend { _ in .init(error: .quotaExceeded, isSaved: false) }
                try a.mac.create("SYNTHETIC-NEW")
            }),
            (.needsNewerVersion, { [self] a, c in
                var newer = try record(try await c.rotate().recordName)
                newer.formatVersion = 2
                insert(newer)
                a.devices.screenDidUnlockOrWake()
            }),
            (.counterMarkRefused, { a, _ in
                a.mac.library.keys.deviceItems[.syncWriterMark] = Data([0])
                a.devices.screenDidUnlockOrWake()
            }),
            (.frozen, { [self] a, c in
                insert(try await c.head(1_000, at: 9, digest: Mac.digest("other")))
                a.devices.screenDidUnlockOrWake()
            }),
            (.libraryGone, { [self] a, _ in
                server.deleteZone(Mac.libraryID)
                a.devices.screenDidUnlockOrWake()
            }),
            (.unreadable, { a, _ in
                try a.mac.vault.store.writeSyncTables { try $0.setState(.binding, Data([0])) }
                a.sync.compare()
            }),
        ]
        for (cause, make) in causes {
            let (a, page, others) = try await openLibrary(["C"]), name = "\(cause)"
            try await make(a, others[0])
            try await until("sync cannot go on: \(name)") { a.devices.syncLeaving?.way == .onThisMacOnly(cause) }
            try await quiet(a, "nothing goes on: \(name)")
            let before = statements
            page.model.perform(.leave)
            XCTAssertEqual(page.question, Self.asked, name)
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Leave"], name)
            let entry = cause == .libraryGone ? "" : "\nRemove its old entry on another Mac."
            XCTAssertEqual(page.questionRow?.text, "This Mac keeps its credentials and stops syncing.\(entry)", name)
            page.model.perform(.confirm)
            page.model.perform(.confirm)
            try await until("it has ended: \(name)") {
                page.values.state == (cause == .unreadable ? .noLibrary : .ended(.left)) && page.question == nil && page.leaving == .idle
            }
            XCTAssertEqual(statements, before, name)
            XCTAssertEqual(a.prompts, 1, name)
        }
    }

    // MARK: A Mac that left

    private func departureButtons(_ page: SyncTestPage) -> [String]? {
        for case .question("“C” left sync. Is it lost or out of your control?", let buttons) in page.rows { return buttons.map(\.title) }
        return nil
    }

    /// It asks whether the Mac is lost, and the answer asks for no authentication.
    func testAMacThatLeftIsAskedAbout() async throws {
        for exposure in [SyncStatement.Exposure.lostOrOutOfControl, .replacedOrReset] {
            let (a, page, others) = try await openLibrary(["C"]), c = try others[0].admission, name = "\(exposure)"
            XCTAssertEqual(page.model.departures, [])
            try await others[0].leave()
            a.devices.screenDidUnlockOrWake()
            try await until("it asks: \(name)") { page.model.departures == [SyncDeparture(admission: c, mac: "C", asks: true)] }
            XCTAssertEqual(departureButtons(page), ["Yes", "No, It Was Replaced or Reset"], name)
            try a.mac.execute("CREATE TRIGGER synthetic BEFORE INSERT ON sync_exposures BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
            let failed = SyncQuestion(subject: .departure(c, exposure), failure: .other)
            page.model.perform(.answerDeparture(c, exposure))
            try await until("it says why: \(name)") { page.question == failed }
            page.model.perform(.leave)
            page.model.perform(.cancel)
            XCTAssertNil(page.question, "the earlier answer does not come back")
            page.model.perform(.answerDeparture(c, exposure))
            try await until("it fails again: \(name)") { page.question == failed }
            page.model.pageClosed()
            XCTAssertNil(page.question, "the next visit does not say it")
            page.model.pageOpened(in: page.window)
            try a.mac.execute("DROP TRIGGER synthetic")
            page.model.perform(.answerDeparture(c, exposure))
            XCTAssertEqual(page.question, SyncQuestion(subject: .departure(c, exposure), isRunning: true), name)
            page.model.perform(.answerDeparture(c, exposure))
            try await until("the answer is in: \(name)") { page.question == nil }
            XCTAssertNil(departureButtons(page), "the question must not flash back")
            XCTAssertEqual(page.model.departures, [SyncDeparture(admission: c, mac: "C", asks: false)], name)
            XCTAssertEqual(a.prompts, 0, name)
            XCTAssertNil(page.window.errorMessage, name)
        }
    }

    /// The page closes under an answer. What becomes of that one then says nothing about another Mac.
    func testAnAnswerThatEndsUnderAnotherOne() async throws {
        let (a, page, others) = try await openLibrary(["C", "D"])
        for mac in others {
            try await mac.coordinator.refresh()
            try await mac.leave()
        }
        let c = try others[0].admission, d = try others[1].admission
        a.devices.screenDidUnlockOrWake()
        try await until("it asks about both") { Set(page.model.departures.filter(\.asks).map(\.admission)) == [c, d] }
        func answers() throws -> [SyncDigest: SyncStatement.Exposure] {
            Dictionary(uniqueKeysWithValues: try a.mac.vault.syncCredentialsToChange().compactMap { exposure in exposure.answer.map { (exposure.admission, $0) } })
        }
        func refuseAnswers(about mac: SyncDigest) throws {
            let row = mac.rawValue.map { String(format: "%02x", $0) }.joined()
            try a.mac.execute("""
                DROP TRIGGER IF EXISTS synthetic;
                CREATE TRIGGER synthetic BEFORE INSERT ON sync_exposures WHEN NEW.entry_id = x'\(row)' BEGIN SELECT RAISE(ABORT, 'synthetic'); END
                """)
        }
        try refuseAnswers(about: d)
        page.model.perform(.answerDeparture(c, .lostOrOutOfControl))
        page.model.perform(.answerDeparture(d, .replacedOrReset))
        XCTAssertEqual(page.question?.subject, .departure(c, .lostOrOutOfControl))
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        page.model.perform(.answerDeparture(d, .replacedOrReset))
        let failed = SyncQuestion(subject: .departure(d, .replacedOrReset), failure: .other)
        try await until("the second one failed") { page.question == failed }
        try await until("the first one counts") { try answers() == [c: .lostOrOutOfControl] }
        try await quiet(a, "both have ended")
        XCTAssertEqual(page.question, failed)

        // The other way round, a failure that nobody waits for is not told about the next one.
        try refuseAnswers(about: c)
        page.model.perform(.answerDeparture(c, .replacedOrReset))
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        page.model.perform(.answerDeparture(d, .replacedOrReset))
        var failures: [SyncFailure?] = []
        try await until("the second one counts") {
            failures.append(page.question?.failure)
            return page.question == nil
        }
        try await quiet(a, "both have ended")
        XCTAssertEqual(failures.compactMap { $0 }, [])
        XCTAssertNil(page.question)
        XCTAssertEqual(try answers(), [c: .lostOrOutOfControl, d: .replacedOrReset])
    }

    func testTheVaultsSessionEndsBeforeAnAnswer() async throws {
        let (a, page, others) = try await openLibrary(["C"]), c = try others[0].admission
        try await others[0].leave()
        a.devices.screenDidUnlockOrWake()
        try await until("it asks") { departureButtons(page) != nil }
        a.mac.vault.endManagementSession()
        page.model.perform(.answerDeparture(c, .lostOrOutOfControl))
        XCTAssertNil(page.question)
        XCTAssertFalse(page.window.hasManagementSession, "the page locks")
        try await quiet(a, "nothing is stored")
        XCTAssertNil(try XCTUnwrap(a.mac.vault.syncCredentialsToChange().first).answer)
    }

    /// Nothing is asked about a Mac of which Credentials to Change has nothing any more.
    func testAMacThatLeftWithNothingToChange() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        try await others[0].leave()
        a.devices.screenDidUnlockOrWake()
        try await until("it asks") { departureButtons(page) != nil }
        let exposure = try XCTUnwrap(a.mac.vault.syncCredentialsToChange().first)
        try a.mac.vault.markSyncExposuresRevoked(admission: exposure.admission, exposure.entries)
        page.model.readAgain()
        try await until("nothing is left to ask") { departureButtons(page) == nil }
        XCTAssertEqual(page.model.departures, [SyncDeparture(admission: exposure.admission, mac: "C", asks: false)])
        XCTAssertTrue(try XCTUnwrap(a.mac.vault.syncCredentialsToChange().first).asks)
    }
}
