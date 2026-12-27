import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

extension SyncTestPage {
    /// What the sheet of a Remove shows.
    var remove: SyncRemoveValues? { model.removeValues }
    var removing: SyncRemoveActions { model.removeActions }
    /// The members, as the group lists them.
    var members: [String] { rows.compactMap { if case .member(let member) = $0 { member.name } else { nil } } }

    func member(_ name: String) -> SyncSettingsPresentation.Member? {
        for case .member(let member) in rows where member.name == name { return member }
        return nil
    }

    /// The group says that the Mac list split, and has **Choose…**.
    var asksForTheList: Bool {
        rows.contains { row in
            guard case .status(let lines, let button?) = row else { return false }
            return lines.first?.text == "Sync is paused: the Mac list split." && button.choosesList && button.isEnabled
        }
    }
}

/// **Remove…** of a Mac, from its row to the end. With **Replace…** it is in `SyncSettingsViewModelTests+RemoveReplacing.swift`.
extension SyncSettingsViewModelTests {
    static let offline = SyncFailure.refused(.device(.iCloudUnavailable))

    /// The page of A, in a library with these Macs, and nothing on its way. `setter` has set the recovery key.
    func openLibrary(_ names: [String], keyOf setter: String? = nil, line: UInt = #line) async throws
        -> (a: SyncServicesMac, page: SyncTestPage, others: [Mac]) {
        let (a, _) = try await pair(.member, others: names), page = try await open(a), others = Array(macs[1...names.count])
        XCTAssertEqual(others.map(\.name), names, line: line)
        for mac in others { try await mac.coordinator.refresh() }
        if setter == "A" {
            page.model.perform(.createRecoveryKey)
            try await save(page)
        } else if let mac = others.first(where: { $0.name == setter }) {
            try await mac.changeKey(.set)
            for mac in others { try await mac.coordinator.refresh() }
            a.devices.screenDidUnlockOrWake()
        }
        try await until("the row says who has set the key", line: line) {
            setter == nil ? page.key == .notSet : page.keyRow?.lines == ["Set by \(setter!)"]
        }
        try await quiet(a, "A has done everything", line: line)
        return (a, page, others)
    }

    /// Opens the sheet for this Mac, and waits until it says what its Remove would do.
    @discardableResult
    func openRemove(_ page: SyncTestPage, _ mac: Mac, line: UInt = #line) async throws -> SyncDigest {
        let target = try mac.admission
        page.model.perform(.remove(target))
        try await until("the review is there", line: line) { page.remove?.isReviewed == true }
        return target
    }

    /// From the question to the second step.
    func answer(_ page: SyncTestPage, isLost: Bool = true, _ choice: SyncRecoveryKeyChoice? = nil, line: UInt = #line) {
        page.removing.answer(isLost)
        if let choice { page.removing.choose(choice) }
        XCTAssertEqual(page.remove?.stage, .confirming, line: line)
    }

    /// The Removes on the chain that A follows, the last one first.
    func removes(_ a: SyncServicesMac) async throws -> [(target: SyncDigest, exposure: SyncStatement.Exposure, key: SyncStatement.RecoveryKeyChange)] {
        try await chain(a).path.reversed().compactMap { statement in
            guard case .remove(let target, let exposure, _, _, let key) = statement.body else { return nil }
            return (target, exposure, key)
        }
    }

    /// The next statement of A is not saved. It says so once the test yields.
    private func failNextStatement(_ a: SyncServicesMac, _ error: SyncTransportError) -> AsyncStream<Void>.Continuation {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        a.log.onSend { batch in
            guard batch.hasStatement else { return nil }
            for await _ in stream { break }
            return .init(error: error, isSaved: false)
        }
        return continuation
    }

    // MARK: From the button to the end

    func testAMacIsRemovedFromTheButtonToTheEnd() async throws {
        let (a, page, others) = try await openLibrary(["C", "D"]), target = try others[0].admission
        XCTAssertEqual(page.member("C")?.removal, .button(SyncGroupButton(title: "Remove…", "remove", .remove(target), .irreversible)))
        XCTAssertNil(page.member("A")?.removal)
        page.model.perform(.leave)
        page.model.actions.perform(.remove(target))
        XCTAssertNil(page.question, "opening Remove cancels Leave")
        page.model.actions.perform(.remove(try others[1].admission))
        XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", isReviewed: false, canReplaceKey: true))
        XCTAssertEqual(page.remove?.canBeAnswered, false)
        page.removing.answer(true)
        XCTAssertEqual(page.remove?.stage, .asking, "nobody knows yet what it would do")
        try await until("it is known") { page.remove == SyncRemoveValues(mac: "C", canReplaceKey: true) }
        page.removing.remove()
        XCTAssertEqual(page.remove?.stage, .asking, "the question comes first")
        page.removing.answer(false)
        page.removing.back()
        XCTAssertEqual(page.remove?.stage, .asking)
        page.removing.answer(true)
        page.removing.answer(false)
        a.script.duringAuthentication = {
            page.removing.back()
            page.removing.choose(.clear)
            page.removing.remove()
            XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", stage: .confirming, canReplaceKey: true, isAuthenticating: true))
        }
        let hold = a.hold(.send)
        page.removing.remove()
        page.removing.remove()
        await hold.reached()
        XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", stage: .removing, canReplaceKey: true))
        XCTAssertEqual(page.member("C")?.removal, .running)
        page.removing.cancel()
        XCTAssertEqual(page.remove?.stage, .removing, "that comes too late")
        await hold.release()
        try await until("the sheet closes") { page.remove == nil }
        XCTAssertNil(page.stage, "there was no key")
        try await until("the row is gone") { page.members == ["A", "D"] }
        XCTAssertEqual(a.script.authenticationReasons, ["remove a Mac from sync"], "one press, one prompt")
        let removed = try await removes(a)
        XCTAssertEqual(removed.map(\.target), [target])
        XCTAssertEqual(removed.first?.exposure, .lostOrOutOfControl)
        XCTAssertFalse(page.rows.contains { if case .question = $0 { true } else { false } }, "the person has answered it")
        XCTAssertNil(page.window.errorMessage)
    }

    /// Both answers, what becomes of the key, and where the sheet goes on.
    func testEachAnswerAndEachChoiceForTheKey() async throws {
        let cases: [(setter: String?, choice: SyncRecoveryKeyChoice?, shown: SyncRemoveValues.RecoveryKey, change: SyncStatement.RecoveryKeyChange)] = [
            (nil, nil, .none, .keep), ("C", nil, .setByThatMac, .clear), ("D", nil, .setByAnother, .keep), ("D", .clear, .setByAnother, .clear),
            ("A", .keep, .setByAnother, .keep),
        ]
        for (index, (setter, choice, shown, change)) in cases.enumerated() {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: setter), isLost = index % 2 == 0
            let name = "\(setter ?? "nobody"), \(String(describing: choice))", goesOn = setter == "C"
            try await openRemove(page, others[0])
            XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", recoveryKey: shown, canReplaceKey: true), name)
            answer(page, isLost: isLost, choice)
            XCTAssertEqual(page.remove?.choice, choice ?? .keep, name)
            page.removing.remove()
            try await until("it is removed: \(name)") { page.remove == nil }
            XCTAssertEqual(page.stage, goesOn ? .offer : nil, "only a key that went with its Mac is worth a new one: \(name)")
            let removed = try await removes(a)
            XCTAssertEqual(removed.first?.exposure, isLost ? .lostOrOutOfControl : .replacedOrReset, name)
            XCTAssertEqual(removed.first?.key, change, name)
            try await until("the rows say it: \(name)") {
                page.members == ["A", "D"] && page.keyRow?.lines == (setter == nil || change == .clear ? [] : ["Set by \(setter!)"])
            }
            guard goesOn else { continue }
            XCTAssertEqual(page.stage, .offer, "also once the status has no key any more")
            page.model.recoveryKeyActions.create()
            page.model.recoveryKeyActions.create()
            try await save(page)
            XCTAssertEqual(page.keyRow?.lines, ["Set by A"])
            XCTAssertEqual(a.prompts, 2)
        }
    }

    /// The offer ends with **Later** and with **Close**, and nothing of it stays in the group.
    func testTheOfferAfterARemove() async throws {
        for isLater in [true, false] {
            let (_, page, others) = try await openLibrary(["C"], keyOf: "C"), name = "later: \(isLater)"
            try await openRemove(page, others[0])
            answer(page)
            page.removing.remove()
            try await until("the key is offered: \(name)") { page.stage == .offer }
            if isLater { page.model.recoveryKeyActions.later() } else { page.model.recoveryKeyActions.close() }
            try await until("the sheet closes: \(name)") { page.stage == nil }
            try await until("the row is the usual one: \(name)") { page.keyRow?.buttons == ["Create…"] }
            XCTAssertNil(page.window.errorMessage, name)
        }
    }

    /// Another Mac sets a key before the Remove or after it. That one stays, so there is nothing to offer.
    func testNoOfferBesideAnotherKey() async throws {
        for isBefore in [true, false] {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "C"), d = others[1], name = "before: \(isBefore)"
            try await openRemove(page, others[0])
            answer(page)
            if !isBefore {
                page.removing.remove()
                try await until("the key is offered") { page.stage == .offer }
                try await d.coordinator.refresh()
            }
            try await d.changeKey(isBefore ? .replace : .set, seed: 6)
            a.devices.screenDidUnlockOrWake()
            try await until("A knows it: \(name)") { page.keyRow?.lines == ["Set by D"] }
            if isBefore {
                page.removing.remove()
                try await until("it is read again") { page.remove?.isChanged == true }
                XCTAssertEqual(page.remove?.recoveryKey, .setByAnother)
                page.removing.remove()
            }
            try await until("the sheet closes: \(name)") { page.remove == nil && page.members == ["A", "D"] }
            XCTAssertNil(page.stage, name)
            XCTAssertEqual(page.keyRow?.lines, ["Set by D"], name)
        }
    }

    /// Whom the target has added, and what the last member is left with.
    func testWhatTheSheetSaysBefore() async throws {
        for (setter, shown, isWithout) in [(nil, .none, true), ("A", .setByAnother, false), ("C", .setByThatMac, true)]
            as [(String?, SyncRemoveValues.RecoveryKey, Bool)] {
            let (_, page, others) = try await openLibrary(["C"], keyOf: setter)
            try await openRemove(page, others[0])
            XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", recoveryKey: shown, canReplaceKey: true, leavesOneMember: true))
            XCTAssertEqual(page.remove?.leavesOneWithoutKey, isWithout, "\(String(describing: setter))")
        }

        // The key of a Mac that has left opens nothing for the one that stays, so nothing is asked about it.
        let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "D"), d = others[1], e = try mac("E")
        try await others[0].add(e)
        try await e.join(addedBy: others[0])
        try await d.coordinator.refresh()
        a.devices.screenDidUnlockOrWake()
        try await until("E is there") { page.members == ["A", "C", "D", "E"] }
        try await openRemove(page, others[0])
        XCTAssertEqual(page.remove?.added, ["E"])
        page.removing.cancel()
        try await others[0].remove(e.admission)
        try await d.coordinator.refresh()
        // It names a head that nobody has, so its Rotate waits.
        try await d.leave(naming: d.signedHead(1_000))
        a.devices.screenDidUnlockOrWake()
        try await until("D has left") { page.members == ["A", "C"] }
        try await openRemove(page, others[0])
        XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", canReplaceKey: true, leavesOneMember: true))
        page.removing.cancel()
    }

    // MARK: Ways out

    /// Whatever closes the sheet ends what the person has not consented to. What they have goes on at the row of its Mac.
    func testEveryWayOutOfTheSheet() async throws {
        enum Step: CaseIterable { case asking, confirming, asked, removing }
        let (a, page, others) = try await openLibrary(["C", "D", "E"])
        let ways: [(name: String, leave: () -> Void, comeBack: () -> Void)] = [
            ("Close", { page.removing.close() }, {}),
            ("the page", { page.model.pageClosed() }, { page.model.pageOpened(in: page.window) }),
            ("the session", { page.window.hasManagementSession = false }, { page.window.hasManagementSession = true }),
        ]
        for (mac, (way, leave, comeBack)) in zip(others, ways) {
            for step in Step.allCases {
                let name = "\(step), \(way)", target = try await openRemove(page, mac), prompts = a.prompts
                var isCancelled = false
                if step != .asking { answer(page) }
                switch step {
                case .asking, .confirming: leave()
                case .asked:
                    // The system closes its prompt then.
                    a.script.authenticationResults = [.cancelled]
                    a.script.duringAuthentication = {
                        leave()
                        for _ in 0..<200 where page.remove != nil { await Task.yield() }
                        isCancelled = Task.isCancelled
                    }
                    page.removing.remove()
                    try await until("the prompt is closed: \(name)") { isCancelled }
                    a.script.duringAuthentication = nil
                case .removing:
                    let hold = a.hold(.send)
                    page.removing.remove()
                    await hold.reached()
                    leave()
                    try await until("the sheet closes: \(name)") { page.remove == nil }
                    comeBack()
                    XCTAssertEqual(page.member(mac.name)?.removal, .running, name)
                    await hold.release()
                }
                try await until("the sheet closes: \(name)") { page.remove == nil }
                comeBack()
                if step == .removing { try await until("it is off the list: \(name)") { !page.members.contains(mac.name) } }
                try await quiet(a, "it is over: \(name)")
                XCTAssertNil(page.remove, name)
                XCTAssertEqual(a.prompts - prompts, [.asking, .confirming].contains(step) ? 0 : 1, name)
                let removed = try await removes(a)
                XCTAssertEqual(removed.contains { $0.target == target }, step == .removing, name)
            }
        }
    }

    func testTheVaultsSessionEndsUnderTheSheet() async throws {
        for choice in [SyncRecoveryKeyChoice.keep, .replace] {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "D")
            try await openRemove(page, others[0])
            answer(page, choice)
            a.mac.vault.endManagementSession()
            page.removing.remove()
            XCTAssertNil(page.remove, "\(choice)")
            XCTAssertFalse(page.window.hasManagementSession, "the page locks: \(choice)")
            XCTAssertEqual(a.prompts, 0, "\(choice)")
        }
    }

    // MARK: What goes wrong

    func testAPromptThatRemovesNobody() async throws {
        let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "D")
        a.script.authenticationResults = [.cancelled, .failed]
        try await openRemove(page, others[0])
        answer(page, .clear)
        for failure in [SyncFailure.authenticationCancelled, .authenticationFailed] {
            page.removing.remove()
            try await until("it says why") { page.remove?.failure == failure }
            XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", stage: .confirming, recoveryKey: .setByAnother, choice: .clear,
                                                         canReplaceKey: true, failure: failure))
        }
        page.removing.back()
        XCTAssertNil(page.remove?.failure, "the question can be answered again")
        XCTAssertEqual(page.remove?.canBeAnswered, true)
        answer(page)
        page.removing.remove()
        try await until("it is removed") { page.remove == nil }
        let removed = try await removes(a)
        XCTAssertEqual(removed.map(\.key), [.clear], "the choice stays")
        XCTAssertEqual(a.prompts, 3)
    }

    /// The sheet says it while it is open, and otherwise the row of the Mac, until the person opens the sheet again.
    func testARemoveThatFailsIsToldOnce() async throws {
        let (a, page, others) = try await openLibrary(["C"]), target = try others[0].admission
        var gate = failNextStatement(a, .networkUnavailable)
        try await openRemove(page, others[0])
        answer(page)
        page.removing.remove()
        try await until("it is on its way") { page.remove?.stage == .removing }
        gate.yield()
        try await until("the sheet says why") { page.remove?.failure == Self.offline }
        XCTAssertEqual(page.remove?.stage, .confirming)
        XCTAssertNil(page.member("C")?.failure)
        XCTAssertNotEqual(page.member("C")?.removal, .running)

        a.mac.clock.advance(by: SyncTransportWait.standard)
        gate = failNextStatement(a, .networkUnavailable)
        page.removing.remove()
        XCTAssertNil(page.remove?.failure, "the earlier failure is gone while the person tries again")
        try await until("it is on its way again") { page.remove?.stage == .removing }
        page.removing.close()
        page.model.pageClosed()
        gate.yield()
        try await until("it has failed") { a.devices.syncRemoval?.states[target] == .failed(.failed(.networkUnavailable)) }
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.member("C")?.failure, Self.offline.notice)
        XCTAssertNil(page.remove)
        a.log.onSend(nil)
        a.mac.clock.advance(by: SyncTransportWait.standard)
        try await openRemove(page, others[0])
        XCTAssertNil(page.member("C")?.failure, "the sheet is about it now")
        answer(page)
        page.removing.remove()
        try await until("it is removed") { page.remove == nil && page.members == ["A"] }
        XCTAssertEqual(a.prompts, 3)
        let removed = try await removes(a)
        XCTAssertEqual(removed.count, 1)
    }

    /// Without a coordinator nobody can say what a Remove would do. Both answers are off, and **Cancel** is the way out.
    func testAReviewThatFails() async throws {
        let (a, page, others) = try await openLibrary(["C"]), target = try others[0].admission
        a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await a.devices.accountMayHaveChanged()
        try await until("sync has stopped") { a.state == .waiting(.accountChanged) }
        page.model.perform(.remove(target))
        try await until("the sheet says why") { page.remove?.failure == .stopped(.otherAccount) }
        XCTAssertEqual(page.remove?.canBeAnswered, false)
        page.removing.answer(true)
        XCTAssertEqual(page.remove?.stage, .asking)
        page.removing.cancel()
        XCTAssertNil(page.remove)
        XCTAssertEqual(a.prompts, 0)
    }

    // MARK: What other Macs do

    /// Another Mac removes it, before the person has answered or while this one does.
    func testAMacThatIsRemovedMeanwhile() async throws {
        for (setter, isRunning) in [(nil, false), (nil, true), ("C", true)] as [(String?, Bool)] {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: setter), name = "\(setter ?? "nobody"), running: \(isRunning)"
            let target = try await openRemove(page, others[0]), order = SyncRemovalOrder(target: target, exposure: .replacedOrReset)
            answer(page)
            if isRunning {
                let hold = a.hold(.send, at: .request)
                page.removing.remove()
                await hold.reached()
                try await others[1].remove(order)
                await hold.release()
            } else {
                try await others[1].remove(order)
                a.devices.screenDidUnlockOrWake()
                try await until("A knows it: \(name)") { page.members == ["A", "D"] }
                XCTAssertNotNil(page.remove, name)
                page.removing.remove()
            }
            try await until("the sheet closes: \(name)") { page.remove == nil }
            XCTAssertEqual(page.stage, setter == nil ? nil : .offer, name)
            try await until("it is off the list: \(name)") { page.members == ["A", "D"] }
            XCTAssertEqual(a.prompts, isRunning ? 1 : 0, name)
            page.model.recoveryKeyActions.close()
            page.model.perform(.remove(target))
            try await until("there is nothing left to remove: \(name)") { page.remove == nil }
        }
    }

    /// The target adds a Mac while the sheet is open. Nobody is asked to consent before they have read of it.
    func testARemoveThatHasChangedIsReadAgain() async throws {
        for choice in [SyncRecoveryKeyChoice.keep, .clear, .replace] {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "D"), c = others[0], e = try mac("E"), name = "\(choice)"
            let target = try await openRemove(page, c)
            answer(page, choice)
            try await c.add(e)
            try await e.join(addedBy: c)
            a.devices.screenDidUnlockOrWake()
            try await until("E is there: \(name)") { page.members == ["A", "C", "D", "E"] }
            XCTAssertEqual(page.remove?.added, [], "it changes nothing under the person's eyes: \(name)")
            page.removing.remove()
            try await until("it is read again: \(name)") { page.remove?.isAuthenticating == false && page.remove?.isChanged == true }
            let changed = SyncRemoveValues(mac: "C", stage: .confirming, added: ["E"], recoveryKey: .setByAnother, choice: choice,
                                           canReplaceKey: true, isChanged: true)
            XCTAssertEqual(page.remove, changed, "the key is the same, and so is the choice: \(name)")
            await settle(a)
            XCTAssertEqual(page.remove, changed, name)
            XCTAssertEqual(a.prompts, 0, name)
            XCTAssertNil(a.devices.syncRecoveryKeys?.open, name)
            if choice == .keep {
                page.removing.back()
                XCTAssertEqual(page.remove?.isChanged, false)
                answer(page)
            }
            page.removing.remove()
            XCTAssertEqual(page.remove?.isChanged, false, name)
            if choice == .replace { try await save(page) }
            try await until("it is removed: \(name)") { page.remove == nil && page.members == ["A", "D", "E"] }
            let removed = try await removes(a)
            XCTAssertEqual(removed.map(\.target), [target], name)
            XCTAssertEqual(a.prompts, 1, name)
        }
    }

    /// The other one of two Macs takes the key over. What was chosen was about the last one.
    func testAKeyThatHasChangedIsReadAgain() async throws {
        let (a, page, others) = try await openLibrary(["C"], keyOf: "A"), c = others[0], prompts = a.prompts
        try await openRemove(page, c)
        XCTAssertEqual(page.remove?.leavesOneWithoutKey, false)
        answer(page, .clear)
        try await c.coordinator.refresh()
        try await c.changeKey(.replace, seed: 6)
        a.devices.screenDidUnlockOrWake()
        try await until("A knows it") { page.keyRow?.lines == ["Set by C"] }
        page.removing.remove()
        try await until("it is read again") { page.remove?.isChanged == true }
        XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", stage: .confirming, recoveryKey: .setByThatMac, choice: .keep, canReplaceKey: true,
                                                     leavesOneMember: true, isChanged: true))
        page.removing.remove()
        try await until("the key has gone with it, so another one is offered") { page.stage == .offer && page.remove == nil }
        XCTAssertEqual(a.prompts, prompts + 1)
    }

    /// Whether a key is offered goes by what the Remove has done, and not by what was read before it.
    func testAKeyThatChangesAfterTheConsent() async throws {
        let cases: [(setter: String?, choice: SyncRecoveryKeyChoice?, by: String, change: Mac.KeyChange, key: SyncStatement.RecoveryKeyChange, offers: Bool)] = [
            (nil, nil, "C", .set, .clear, true), ("D", nil, "C", .replace, .clear, true), ("D", .clear, "C", .replace, .clear, false),
            ("C", nil, "D", .replace, .keep, false), ("D", .clear, "D", .replace, .keep, false),
        ]
        for (setter, choice, by, change, key, offers) in cases {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: setter), name = "\(setter ?? "nobody"), \(by), \(String(describing: choice))"
            try await openRemove(page, others[0])
            answer(page, choice)
            let hold = a.hold(.send, at: .request)
            page.removing.remove()
            await hold.reached()
            let other = try XCTUnwrap(others.first { $0.name == by })
            try await other.coordinator.refresh()
            try await other.changeKey(change, seed: 6)
            await hold.release()
            try await until("it is removed: \(name)") { page.remove == nil && page.members == ["A", "D"] }
            XCTAssertEqual(page.stage, offers ? .offer : nil, name)
            let removed = try await removes(a)
            XCTAssertEqual(removed.first?.key, key, name)
            await settle(a)
            XCTAssertEqual(page.stage, offers ? .offer : nil, "also once the status says it: \(name)")
            XCTAssertEqual(a.prompts, 1, name)
        }
    }

    func testThisMacIsRemovedBeforeItAnswers() async throws {
        let (a, page, others) = try await openLibrary(["C", "D"])
        try await openRemove(page, others[0])
        try await others[1].remove(a.mac.admission)
        a.devices.screenDidUnlockOrWake()
        try await until("this Mac is out") { page.values.state == .ended(.removed) }
        await settle(a)
        XCTAssertNil(page.remove)
        XCTAssertEqual(a.prompts, 0)
    }

    /// This Mac is removed itself, so there is no library any more that a new key would be for.
    func testThisMacIsRemovedMeanwhile() async throws {
        let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "C"), hold = a.hold(.send, at: .request)
        try await openRemove(page, others[0])
        answer(page)
        page.removing.remove()
        await hold.reached()
        try await others[1].remove(a.mac.admission)
        await hold.release()
        try await until("the sheet closes") { page.values.state == .ended(.removed) && page.remove == nil }
        await settle(a)
        XCTAssertNil(page.stage)
    }

    /// At a fork the person has to choose first. The group says so, and the sheet closes without a word.
    func testAForkClosesTheSheet() async throws {
        for choice in [SyncRecoveryKeyChoice.keep, .replace] {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "D"), c = others[0], d = others[1], name = "\(choice)"
            try await openRemove(page, c)
            answer(page, choice)
            _ = try await fork(d, { try await d.rotate() }, { try await c.rotate() })
            a.devices.screenDidUnlockOrWake()
            try await until("the fork is here: \(name)") { a.status?.freeze == .fork }
            page.removing.remove()
            try await until("the sheet closes: \(name)") { page.remove == nil && page.model.recoveryKeyStep == nil }
            XCTAssertNil(page.stage, name)
            XCTAssertNil(a.devices.syncRecoveryKeys?.open, name)
            XCTAssertNil(page.member("C")?.failure, name)
            XCTAssertTrue(page.asksForTheList, "the group says why: \(name)")
            XCTAssertEqual(a.prompts, 0, name)
        }
    }

    /// The sheet of one Mac stands while another one is removed, and ends with its own.
    func testASheetWhileAnotherRemoveRuns() async throws {
        let (a, page, others) = try await openLibrary(["C", "D", "E"]), hold = a.hold(.send, at: .request)
        let first = try await openRemove(page, others[0])
        answer(page)
        page.removing.remove()
        await hold.reached()
        page.removing.close()
        XCTAssertNil(page.remove)
        let second = try await openRemove(page, others[1])
        XCTAssertEqual(page.remove?.mac, "D")
        answer(page, isLost: false)
        await hold.release()
        try await until("C is off the list") { page.members == ["A", "D", "E"] }
        await settle(a)
        XCTAssertEqual(page.remove, SyncRemoveValues(mac: "D", stage: .confirming, canReplaceKey: true))
        page.removing.remove()
        try await until("D is too") { page.remove == nil && page.members == ["A", "E"] }
        let removed = try await removes(a)
        XCTAssertEqual(removed.map(\.target), [second, first])
        XCTAssertEqual(removed.map(\.exposure), [.replacedOrReset, .lostOrOutOfControl])
        XCTAssertEqual(a.prompts, 2)
    }
}
