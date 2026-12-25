import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

extension SyncTestPage {
    /// What the sheet for the recovery key shows.
    var stage: SyncRecoveryKeyStage? { model.recoveryKeyStage }
    var newKey: SyncShownRecoveryKey? { if case .key(let shown)? = stage { shown } else { nil } }
    var key: SyncCurrentRecoveryKey? { values.library?.recoveryKey }
    var question: SyncQuestion? { values.library?.question }
    /// The lines and the buttons that are on, in the row of the key. Nil without the row.
    var keyRow: (lines: [String], buttons: [String])? {
        for case .recoveryKey(_, let lines, let buttons) in rows { return (lines.map(\.text), buttons.filter(\.isEnabled).map(\.title)) }
        return nil
    }
}

/// The recovery key on the page: its sheet, its question, its offer and its row.
extension SyncSettingsViewModelTests {
    static let removing = SyncQuestion(subject: .removeRecoveryKey)

    /// The page of a member that knows that its library has no key.
    func openWithoutKey(others: [String] = []) async throws -> (a: SyncServicesMac, page: SyncTestPage) {
        let (a, _) = try await pair(.member, others: others), page = try await open(a)
        try await until("the chain says that there is no key") { page.key == .notSet }
        return (a, page)
    }

    /// The person saves the key that the sheet is about to show. Returns the statement that set it.
    @discardableResult
    func save(_ page: SyncTestPage, line: UInt = #line) async throws -> SyncDigest {
        try await until("the key is shown", line: line) { page.newKey != nil }
        try await typeAndConfirm(page, line: line)
        XCTAssertNil(page.stage, line: line)
        // The status may still be about the one before.
        let set = await page.mac.sync.running?.coordinator.pass?.chain.state.recoveryKey?.statement
        try await until("the row knows that it is saved", line: line) {
            page.mac.status?.recoveryKey.map { $0.statement == set && !$0.isUnsaved } ?? false
        }
        return try XCTUnwrap(set, line: line)
    }

    func typeAndConfirm(_ page: SyncTestPage, line: UInt = #line) async throws {
        page.model.recoveryKeyActions.type(try XCTUnwrap(RecoveryKeyConfirmation.groups(of: page.newKey?.key.groupedText).last, line: line))
        XCTAssertEqual(page.newKey?.isConfirmed, true, line: line)
        await page.model.confirmRecoveryKey()
    }

    // MARK: From the button to the row

    func testAKeyIsCreatedFromTheButtonToTheRow() async throws {
        let (a, page) = try await openWithoutKey(), set = SyncCurrentRecoveryKey.set(.init(setter: try a.mac.admission))
        XCTAssertEqual(page.keyRow?.buttons, ["Create…"])
        a.script.duringAuthentication = {
            XCTAssertEqual(page.stage, .working)
            page.model.perform(.createRecoveryKey)
        }
        page.model.actions.perform(.createRecoveryKey)
        page.model.actions.perform(.createRecoveryKey)
        XCTAssertEqual(page.stage, .working)
        try await until("the key is shown") { page.newKey != nil }
        XCTAssertEqual(a.script.authenticationReasons, ["create a recovery key"], "one press, one prompt")
        try await until("the row has it") { page.key == set }
        XCTAssertEqual(a.status?.recoveryKey?.isUnsaved, true)
        XCTAssertEqual(page.keyRow?.lines, ["Set by A"], "the sheet still shows it")

        let text = try XCTUnwrap(page.newKey?.key.groupedText), notes = a.script.activityNotes
        page.model.recoveryKeyActions.copy()
        XCTAssertEqual(a.script.copiedKeys, [text])
        page.model.recoveryKeyActions.type("SYNTHETIC-TYPED")
        XCTAssertEqual(a.script.activityNotes, notes + 2, "typing keeps the session open, as copying does")
        XCTAssertEqual(page.newKey?.isConfirmed, false)
        await page.model.confirmRecoveryKey()
        XCTAssertEqual(page.newKey?.key.groupedText, text, "nothing is saved by that")

        // Neither the key nor what is typed is in what the model follows, nor in what its values print.
        let followed = try XCTUnwrap(Mirror(reflecting: page.model).children.first { $0.label == "followed" }?.value)
        for printed in [String(reflecting: followed), String(reflecting: page.values), String(describing: page.stage), String(reflecting: page.stage)] {
            for secret in [text, text.replacingOccurrences(of: "-", with: ""), "SYNTHETIC-TYPED"] { XCTAssertFalse(printed.contains(secret)) }
        }
        XCTAssertTrue(String(reflecting: followed).contains("showing"))

        page.model.recoveryKeyActions.type(try XCTUnwrap(RecoveryKeyConfirmation.groups(of: text).last))
        page.model.recoveryKeyActions.done()
        page.model.recoveryKeyActions.done()
        try await until("the sheet closes") { page.stage == nil }
        try await until("the status knows it too") {
            XCTAssertEqual(page.key, set, "it was never said not to be saved")
            return a.status?.recoveryKey?.isUnsaved == false
        }
        XCTAssertEqual(page.keyRow?.lines, ["Set by A"])
        XCTAssertEqual(page.keyRow?.buttons, ["Replace…", "Remove…"])
        XCTAssertNil(page.window.errorMessage)
    }

    func testAKeyIsReplacedAndRemoved() async throws {
        let (a, page) = try await openWithoutKey()
        page.model.perform(.createRecoveryKey)
        let first = try await save(page)
        page.model.perform(.replaceRecoveryKey)
        page.model.perform(.replaceRecoveryKey)
        let second = try await save(page)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(page.keyRow?.lines, ["Set by A"])

        page.model.perform(.removeRecoveryKey)
        XCTAssertEqual(page.question, Self.removing)
        XCTAssertNil(page.stage)
        page.model.perform(.cancel)
        XCTAssertNil(page.question)
        XCTAssertEqual(a.prompts, 2, "nobody has answered it")
        page.model.perform(.removeRecoveryKey)
        a.script.duringAuthentication = {
            XCTAssertEqual(page.question, SyncQuestion(subject: .removeRecoveryKey, isRunning: true))
            XCTAssertEqual(page.keyRow?.buttons, [])
            page.model.perform(.confirm)
        }
        page.model.perform(.confirm)
        page.model.perform(.confirm)
        try await until("it is gone") { page.key == .notSet && page.question == nil }
        XCTAssertEqual(a.script.authenticationReasons, ["create a recovery key", "replace the recovery key", "remove the recovery key"])
        XCTAssertEqual(page.keyRow?.buttons, ["Create…"])
        XCTAssertNil(a.devices.syncRecoveryKeys?.open)
    }

    // MARK: Prompts and failures

    func testAnAuthenticationThatDoesNotGetThrough() async throws {
        let (a, page) = try await openWithoutKey()
        a.script.authenticationResults = [.cancelled, .failed]
        page.model.perform(.createRecoveryKey)
        try await until("the sheet closes") { page.stage == nil }
        page.model.perform(.createRecoveryKey)
        try await until("the sheet says why") { page.stage == .failed(.authenticationFailed) }
        page.model.recoveryKeyActions.tryAgain()
        page.model.recoveryKeyActions.tryAgain()
        XCTAssertEqual(page.stage, .working)
        let key = try await save(page)

        // The question stays, and its answer asks again.
        a.script.authenticationResults = [.cancelled, .failed]
        page.model.perform(.removeRecoveryKey)
        page.model.perform(.confirm)
        try await until("it is asked again") { a.prompts == 4 && page.question == Self.removing }
        page.model.perform(.confirm)
        try await until("it says why") { page.question == SyncQuestion(subject: .removeRecoveryKey, failure: .authenticationFailed) }
        XCTAssertEqual(page.keyRow?.buttons, ["Replace…", "Remove…"])
        XCTAssertEqual(a.status?.recoveryKey?.statement, key)
        page.model.perform(.confirm)
        try await until("it is gone") { page.key == .notSet && page.question == nil }
        XCTAssertEqual(a.prompts, 6)
    }

    /// What the person has consented to goes on once there is a connection.
    func testWithoutAConnectionTheConsentStays() async throws {
        let (a, page) = try await openWithoutKey(), offline = SyncFailure.refused(.device(.iCloudUnavailable))
        func cut() { a.log.onSend { $0.hasStatement ? .init(error: .networkUnavailable, isSaved: false) : nil } }
        func mend() {
            a.log.onSend(nil)
            a.mac.clock.advance(by: SyncTransportWait.standard)
        }
        cut()
        page.model.perform(.createRecoveryKey)
        try await until("it says why") { page.stage == .failed(offline) }
        page.model.recoveryKeyActions.tryAgain()
        XCTAssertEqual(page.stage, .working)
        try await until("it says so again") { page.stage == .failed(offline) }
        mend()
        page.model.recoveryKeyActions.tryAgain()
        page.model.recoveryKeyActions.tryAgain()
        try await save(page)
        XCTAssertEqual(a.prompts, 1)

        cut()
        page.model.perform(.removeRecoveryKey)
        page.model.perform(.confirm)
        try await until("the question says why") { page.question == SyncQuestion(subject: .removeRecoveryKey, failure: offline) }
        mend()
        page.model.perform(.confirm)
        try await until("it is gone") { page.key == .notSet && page.question == nil }
        XCTAssertEqual(a.prompts, 2)
    }

    // MARK: Ways out

    /// Whatever closes the sheet ends its flow, at each step: another one can begin, and a key that nobody has saved is said to
    /// be that.
    func testEveryWayOutEndsTheFlow() async throws {
        enum Step: CaseIterable { case asked, sent, failed, shown }
        let (a, page) = try await openWithoutKey()
        let ways: [(name: String, leave: () -> Void, comeBack: () -> Void)] = [
            ("Close", { page.model.recoveryKeyActions.close() }, {}),
            ("the page", { page.model.pageClosed() }, { page.model.pageOpened(in: page.window) }),
            ("the session", { page.window.hasManagementSession = false }, { page.window.hasManagementSession = true }),
        ]
        for step in Step.allCases {
            for (way, leave, comeBack) in ways {
                let name = "\(step), \(way)"
                // What still goes out after the last one would be held instead of the statement.
                try await quiet(a, "the next one may begin: \(name)")
                let hadKey = page.key != .notSet, before = a.status?.recoveryKey?.statement
                var hold: InMemorySyncTransport.Hold?, isCancelled = false
                switch step {
                case .asked:
                    a.script.duringAuthentication = {
                        leave()
                        for _ in 0..<200 where page.stage != nil { await Task.yield() }
                        isCancelled = Task.isCancelled
                    }
                case .sent: hold = a.hold(.send)
                case .failed: a.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: false) : nil }
                case .shown: break
                }
                page.model.perform(hadKey ? .replaceRecoveryKey : .createRecoveryKey)
                XCTAssertEqual(page.stage, .working, name)
                switch step {
                case .asked:
                    try await until("the system has closed its prompt: \(name)") { isCancelled }
                case .sent:
                    await hold?.reached()
                    leave()
                case .failed:
                    try await until("it says why: \(name)") { if case .failed = page.stage { true } else { false } }
                    leave()
                case .shown:
                    try await until("the key is shown: \(name)") { page.newKey != nil }
                    leave()
                }
                try await until("the sheet closes: \(name)") { page.stage == nil }
                XCTAssertNil(a.devices.syncRecoveryKeys?.open, name)
                await hold?.release()
                a.script.duringAuthentication = nil
                a.log.onSend(nil)
                comeBack()
                // A fetch that still runs would answer the next trigger.
                try await quiet(a, "it is over: \(name)")
                XCTAssertNil(page.stage, name)
                switch step {
                case .asked, .failed: XCTAssertEqual(page.key != .notSet, hadKey, name)
                case .sent, .shown:
                    // It knows only from iCloud that a statement whose answer it no longer waited for is there.
                    a.devices.screenDidUnlockOrWake()
                    try await until("the row says it: \(name)") {
                        a.status?.recoveryKey?.statement != before && page.keyRow?.lines.first == "The recovery key wasn't saved."
                    }
                    XCTAssertEqual(page.keyRow?.buttons, ["Replace…", "Remove…"], name)
                }
            }
        }
        // Until there is another one, the row goes on about the last.
        a.script.duringAuthentication = { XCTAssertEqual(page.keyRow?.lines.first, "The recovery key wasn't saved.") }
        page.model.perform(.replaceRecoveryKey)
        try await save(page)
        XCTAssertEqual(page.keyRow?.lines, ["Set by A"])

        // **Cancel** of the question does it too, while it runs.
        a.script.duringAuthentication = {
            page.model.perform(.cancel)
            XCTAssertNil(page.question)
            XCTAssertTrue(Task.isCancelled)
        }
        page.model.perform(.removeRecoveryKey)
        page.model.perform(.confirm)
        try await until("it is called off") { page.question == nil }
        XCTAssertNil(a.devices.syncRecoveryKeys?.open)
        await settle(a)
        XCTAssertEqual(page.keyRow?.lines, ["Set by A"])
    }

    /// The window outlives the vault's session. Then nothing begins, and the page locks.
    func testWithoutASessionThePageLocks() async throws {
        let (a, page) = try await openWithoutKey()
        a.mac.vault.endManagementSession()
        page.model.perform(.createRecoveryKey)
        XCTAssertNil(page.stage)
        XCTAssertFalse(page.window.hasManagementSession)
        XCTAssertEqual(a.prompts, 0)
    }

    func testOneSheetOrQuestionIsOpen() async throws {
        let (a, page) = try await openWithoutKey()
        page.model.perform(.createRecoveryKey)
        await page.model.addMac()
        page.model.joinLibrary()
        try await until("the key is shown") { page.newKey != nil }
        await page.model.addMac()
        page.model.joinLibrary()
        page.model.perform(.removeRecoveryKey)
        XCTAssertNil(page.add, "the key comes first")
        XCTAssertNil(page.model.joinValues)
        XCTAssertNil(page.question)
        try await save(page)

        // While the question runs nothing else opens. Before that whatever does closes it.
        a.script.authenticationResults = [.cancelled]
        a.script.duringAuthentication = {
            await page.model.addMac()
            page.model.joinLibrary()
            page.model.perform(.replaceRecoveryKey)
            XCTAssertNil(page.add)
            XCTAssertNil(page.model.joinValues)
            XCTAssertNil(page.stage)
        }
        page.model.perform(.removeRecoveryKey)
        page.model.perform(.confirm)
        try await until("it is asked again") { a.prompts == 2 && page.question == Self.removing }
        a.script.duringAuthentication = nil
        _ = try await showLink(page)
        XCTAssertNil(page.question)
        page.model.perform(.removeRecoveryKey)
        page.model.perform(.replaceRecoveryKey)
        XCTAssertNil(page.question, "the other sheet comes first")
        XCTAssertNil(page.stage)
        page.model.addActions.cancel()
        try await until("the other sheet is closed") { page.add == nil }
        page.model.perform(.removeRecoveryKey)
        page.model.joinLibrary()
        XCTAssertNil(page.question)
        XCTAssertNotNil(page.model.joinValues)
        page.model.perform(.replaceRecoveryKey)
        XCTAssertNil(page.stage)
        XCTAssertEqual(a.prompts, 2)
    }

    // MARK: What other Macs do

    func testAKeyThatAnotherMacChangesMeanwhile() async throws {
        let (a, page) = try await openWithoutKey(others: ["C"]), c = macs[1]
        try await c.coordinator.refresh()
        try await until("A has sent everything") { await a.isIdle }
        let hold = a.hold(.send, at: .request)
        page.model.perform(.createRecoveryKey)
        await hold.reached()
        try await c.changeKey(.set)
        await hold.release()
        try await until("the sheet closes") { page.stage == nil }
        // The append has read only the chain, and the next fetch brings the envelope.
        a.devices.screenDidUnlockOrWake()
        try await until("the row has the other key") { page.keyRow?.lines == ["Set by C"] }

        // Once it was on screen, the person has to know that it is not the one.
        page.model.perform(.replaceRecoveryKey)
        try await until("the key is shown") { page.newKey != nil }
        try await c.coordinator.refresh()
        try await c.changeKey(.replace, seed: 6)
        a.devices.screenDidUnlockOrWake()
        try await until("A knows it") { a.status?.recoveryKey?.setter == (try c.admission) }
        try await typeAndConfirm(page)
        XCTAssertEqual(page.stage, .overtaken)
        page.model.recoveryKeyActions.close()
        XCTAssertNil(page.stage)
        XCTAssertEqual(page.keyRow?.lines, ["Set by C"])
        XCTAssertEqual(a.prompts, 2)

        // The question is about the key that was on screen, and goes with the row.
        page.model.perform(.removeRecoveryKey)
        try await c.coordinator.refresh()
        let last = try await c.changeKey(.replace, seed: 7)
        a.devices.screenDidUnlockOrWake()
        try await until("A knows it") { a.status?.recoveryKey?.statement == last.digest }
        XCTAssertEqual(page.question, Self.removing)
        page.model.perform(.confirm)
        try await until("the question closes") { page.question == nil }
        XCTAssertEqual(a.prompts, 2, "nobody was asked")
        XCTAssertEqual(a.status?.recoveryKey?.statement, last.digest)
        page.model.perform(.removeRecoveryKey)
        try await c.changeKey(.remove)
        a.devices.screenDidUnlockOrWake()
        try await until("the question goes with the row") { page.key == .notSet && page.model.recoveryKeyStep == nil }
        XCTAssertNil(page.question)
    }

    /// A fork in which this Mac has replaced the key and another one has not. Whoever goes back to the earlier key may have saved
    /// only the later one.
    func testAChoiceAtAForkMayBringAnEarlierKeyBack() async throws {
        for goesBack in [true, false] {
            let (a, page) = try await openWithoutKey(others: ["C"]), c = macs[1], name = "goes back: \(goesBack)"
            page.model.perform(.createRecoveryKey)
            let first = try await save(page)
            try await c.coordinator.refresh()
            try await until("A has sent everything") { await a.isIdle }
            server.ignoresChangeTags = true
            let hold = a.hold(.send, at: .request)
            page.model.perform(.replaceRecoveryKey)
            await hold.reached()
            let other = try await c.rotate()
            await hold.release()
            let second = try await save(page)
            server.ignoresChangeTags = false
            a.devices.screenDidUnlockOrWake()
            try await until("A has met the fork: \(name)") { a.status?.freeze == .fork }
            XCTAssertEqual(page.keyRow?.buttons, [], name)
            // The group says why, so what somebody has pressed just before closes without a word.
            for action in [SyncGroupAction.replaceRecoveryKey, .removeRecoveryKey] {
                page.model.perform(action)
                page.model.perform(.confirm)
                try await until("it closes: \(name), \(action)") { page.model.recoveryKeyStep == nil }
                XCTAssertNil(a.devices.syncRecoveryKeys?.open, name)
                XCTAssertEqual(a.prompts, 2, name)
            }

            try await a.sync.withCoordinator { coordinator in
                let branches = try await coordinator.openForks.flatMap(\.branches)
                let chosen = try XCTUnwrap(branches.first { $0.child == (goesBack ? other.digest : second) })
                try await coordinator.choose(chosen, using: .accepted)
            }
            a.devices.screenDidUnlockOrWake()
            try await until("the fork is over: \(name)") { a.status.map { $0.freeze == nil && $0.recoveryKey?.statement == (goesBack ? first : second) } ?? false }
            try await until("the row says it: \(name)") { page.keyRow?.lines == [goesBack ? "The recovery key wasn't saved." : "Set by A"] }
            try await until("the buttons are on: \(name)") { page.keyRow?.buttons == ["Replace…", "Remove…"] }
            page.model.perform(.replaceRecoveryKey)
            try await save(page)
            XCTAssertEqual(page.keyRow?.lines, ["Set by A"], name)
        }
    }

    // MARK: The offer

    func testAFoundingOffersAKey() async throws {
        let (a, b) = try await pair(.founder), page = try await open(a)
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        try await take(a)
        try await until("it is added") { page.add?.stage == .added(mac: "B") && page.model.offersRecoveryKey }
        XCTAssertNil(page.stage)
        let prompts = a.prompts
        page.model.addActions.close()
        XCTAssertNil(page.add)
        XCTAssertEqual(page.stage, .offer, "the same sheet goes on")
        a.script.authenticationResults = [.cancelled]
        page.model.recoveryKeyActions.create()
        page.model.recoveryKeyActions.create()
        XCTAssertEqual(page.stage, .working)
        try await until("the offer is there again") { page.stage == .offer }
        XCTAssertEqual(a.prompts, prompts + 1)
        a.script.authenticationResults = [.failed]
        page.model.recoveryKeyActions.create()
        try await until("it says why") { page.stage == .failed(.authenticationFailed) }
        page.model.recoveryKeyActions.close()
        XCTAssertNil(page.stage)
        XCTAssertEqual(page.keyRow?.buttons, ["Later", "Create…"], "it still stands in the group")
        page.model.perform(.createRecoveryKey)
        try await save(page)
        try await until("the offer has ended") { !page.model.offersRecoveryKey }
        XCTAssertEqual(page.keyRow?.buttons, ["Replace…", "Remove…"])
    }

    func testLaterEndsTheOffer() async throws {
        for inTheSheet in [true, false] {
            let (a, b) = try await pair(.founder), page = try await open(a), name = "in the sheet: \(inTheSheet)"
            _ = try await showLink(page)
            _ = try await confirmTheOpenOne(a, b)
            try await take(a)
            try await until("it is added: \(name)") { page.add?.stage == .added(mac: "B") && page.model.offersRecoveryKey }
            page.model.addActions.close()
            XCTAssertEqual(page.stage, .offer, name)
            if inTheSheet {
                page.model.recoveryKeyActions.later()
                page.model.recoveryKeyActions.later()
            } else {
                page.model.pageClosed()
                XCTAssertNil(page.stage)
                page.model.pageOpened(in: page.window)
                try await until("the group offers it") { page.keyRow?.buttons == ["Later", "Create…"] }
                page.model.perform(.declineRecoveryKey)
                page.model.perform(.declineRecoveryKey)
            }
            try await until("it is over: \(name)") { page.stage == nil && page.keyRow?.buttons == ["Create…"] }
            XCTAssertNil(page.window.errorMessage)
            page.model.pageClosed()
            try await relaunch(a)
            let later = try await open(a)
            try await until("the chain is read: \(name)") { later.key == .notSet }
            XCTAssertEqual(later.keyRow?.buttons, ["Create…"], name)
            XCTAssertNil(later.stage, name)
        }
    }

    /// The offer goes with what it is made of, as once another Mac has set a key.
    func testTheOfferEndsByItself() async throws {
        let (a, b) = try await pair(.founder), page = try await open(a)
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        try await take(a)
        try await until("it is added") { page.add?.stage == .added(mac: "B") && page.model.offersRecoveryKey }
        page.model.addActions.close()
        XCTAssertEqual(page.stage, .offer)
        try a.mac.vault.endSyncRecoveryKeyOffer()
        page.model.readAgain()
        try await until("the sheet closes") { page.model.recoveryKeyStep == nil }
        XCTAssertNil(page.stage)
    }

    /// Nor after one that has founded a library but was not seen to its end.
    func testNoOfferAfterAnotherAdd() async throws {
        let (a, b) = try await pair(.member), page = try await open(a)
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        try await take(a)
        try await until("it is added") { page.add?.stage == .added(mac: "B") }
        page.model.addActions.close()
        XCTAssertNil(page.add)
        XCTAssertNil(page.stage)

        let (founder, joiner) = try await pair(.founder), early = try await open(founder)
        _ = try await showLink(early)
        _ = try await confirmTheOpenOne(founder, joiner)
        let hold = try await takeAndHoldTheAdd(founder, at: .request)
        // It is there, but the services say so only after the Add.
        early.model.readAgain()
        try await until("the library is there") { early.model.offersRecoveryKey }
        XCTAssertEqual(early.add?.founds, true)
        early.model.addActions.close()
        XCTAssertNil(early.add)
        XCTAssertNil(early.stage, "nobody has pressed Done")
        await hold.release()

        for continues in [true, false] {
            let (a, _, _) = try await stopped(stops[4], .founder), page = try await open(a), name = "continues: \(continues)"
            a.letGo()
            await page.model.continueAdd()
            if !continues { page.model.addActions.close() }
            try await until("it is added: \(name)") { continues ? page.add?.stage == .added(mac: "B") : a.enrollment.state == .idle }
            try await until("the group offers it: \(name)") { page.keyRow?.buttons.contains("Later") == true }
            page.model.addActions.close()
            XCTAssertNil(page.stage, name)
        }
    }

    // MARK: Before the chain is read

    /// After a launch nobody knows of a key at first. The group never says that there is none while there is one.
    func testAKeyIsNotDeniedBeforeTheChainIsRead() async throws {
        var (a, page) = try await openWithoutKey()
        for hasKey in [false, true] {
            if hasKey {
                page.model.perform(.createRecoveryKey)
                try await save(page)
            }
            for isOffline in [false, true] {
                let name = "key: \(hasKey), offline: \(isOffline)"
                page.model.pageClosed()
                var hold: InMemorySyncTransport.Hold?
                a.prepare { hold = $0.holdNext(.fetch, at: .request) }
                try await relaunch(a)
                page = try await open(a)
                try await until("it is about to fetch: \(name)") { hold != nil && a.status != nil }
                await hold?.reached()
                await settle(a)
                XCTAssertEqual(page.key, .unknown, name)
                XCTAssertNil(page.keyRow, name)
                if isOffline { a.log.fetchError = .networkUnavailable }
                await hold?.release()
                try await until("it is read: \(name)") {
                    if hasKey { XCTAssertNotEqual(page.key, .notSet, name) }
                    return page.key != .unknown
                }
                XCTAssertEqual(page.keyRow?.lines, hasKey ? ["Set by A"] : [], name)
                a.log.fetchError = nil
                a.mac.clock.advance(by: SyncTransportWait.standard)
            }
        }
    }

    // MARK: Words

    func testWhyAFlowDidNotGetThrough() {
        let cases: [(any Error, SyncFailure?)] = [
            (SyncCoordinatorError.needsNewerVersion, .stopped(.needsNewerVersion)), (SyncRecoveryKeyRefusal.needsNewerVersion, .stopped(.needsNewerVersion)),
            (SyncTransportError.notResponding, .stopped(.notResponding)), (SyncTransportError.quotaExceeded, .stopped(.storageFull)),
            (SyncTransportError.zoneMissing, .stopped(.libraryGone)), (SyncUnavailable(state: .waiting(.accountChanged)), .stopped(.otherAccount)),
            (SyncUnavailable(state: .waiting(.noAccount)), .refused(.device(.accountUnavailable(.noAccount)))),
            (SyncUnavailable(state: .waiting(.restricted)), .refused(.device(.accountUnavailable(.restricted)))),
            (SyncTransportError.networkUnavailable, .refused(.device(.iCloudUnavailable))), (SyncTransportError.timedOut, .refused(.device(.iCloudUnavailable))),
            (SyncTransportError.rateLimited(retryAfter: 3), .refused(.device(.iCloudUnavailable))),
            (SyncTransportError.accountUnavailable, .refused(.device(.iCloudUnavailable))),
            (SyncCoordinatorError.notApplied, .stopped(.iCloud)), (SyncCounterError.noCompleteFetch, .stopped(.iCloud)),
            (SyncUnavailable(state: .unreadable), .refused(.unreadable)), (SyncStorageError.writerMarkRegression, .refused(.unreadable)),
            (DeviceIdentityError.authenticationCancelled, .authenticationCancelled), (DeviceIdentityError.authenticationFailed, .authenticationFailed),
            (SyncCoordinatorError.forkOpen, nil), (SyncRecoveryKeyRefusal.frozen, nil),
            (SyncRecoveryKeyRefusal.envelopeMissing, .other), (SyncCoordinatorError.changeNoLongerApplies, .other), (SyncTransportError.other, .other),
            (SyncUnavailable(state: .noLibrary), .other), (CocoaError(.fileNoSuchFile), .other), (VaultError.managementAuthenticationRequired, .other),
        ]
        for (error, failure) in cases { XCTAssertEqual(SyncFailure(error), failure, "\(error)") }
    }
}
