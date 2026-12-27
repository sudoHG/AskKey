import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Restore from iCloud…** on the page (credential-sync spec → Recovery key, rotation and restore, Mac App and copy): what its
/// sheet shows at each phase of `SyncRestoreFlow`. What ends it is in `+Stops`, the old library in `+OldLibrary`, a backup
/// first and the views in `+Backup`. Synthetic values only.
final class SyncSettingsRestoreTests: SyncSettingsRestoreTestCase {
    // MARK: The whole way

    func testFromTheKeyToTheOfferOfANewOne() async throws {
        try await library()
        let page = try await open(), app = app!
        XCTAssertEqual(page.canStart, true)
        XCTAssertEqual(page.beside, ["Restore from iCloud…"])
        page.model.actions.perform(.restore)
        let flow = try XCTUnwrap(app.devices.syncRestore)
        page.model.actions.perform(.restore)
        page.model.joinLibrary()
        XCTAssertTrue(app.devices.syncRestore === flow)
        XCTAssertNil(page.join, "one sheet at a time")
        XCTAssertNil(page.window.errorMessage)
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .key(nil)))
        XCTAssertTrue(page.values.isPairing)
        XCTAssertEqual(page.canStart, false)
        XCTAssertEqual(page.beside, [])

        var hold = holdNext(.scanZone)
        let key = page.restoring
        key.open(written.groupedText)
        key.open(written.groupedText)
        try await until("it reads") { hold() != nil }
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .reading))
        await hold()?.release()
        try await until("the library is there") { page.library != nil }
        XCTAssertEqual(page.library?.macs, ["A"])
        XCTAssertEqual(app.log.count(.scan), 1, "one press, one search")

        let library = page.restoring
        library.review()
        library.review()
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .preview(Self.counts)))
        XCTAssertEqual(app.prompts, 0, "looking takes no authentication")
        app.script.duringAuthentication = {
            XCTAssertEqual(page.restore, SyncRestoreValues(stage: .reading), "one screen for the prompt and the read")
        }
        hold = holdNext(.createZone)
        let preview = page.restoring
        preview.restore()
        preview.restore()
        try await until("it founds") { hold() != nil }
        await hold()?.reached()
        XCTAssertEqual(flow.phase, .founding)
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .replacing))
        XCTAssertEqual(try app.mac.credentials, [Self.one])
        await hold()?.release()

        var shown: [SyncRestoreValues?] = []
        try await until("a new key is offered") {
            if shown.last != page.restore { shown.append(page.restore) }
            return page.restore == Self.offer
        }
        XCTAssertEqual(shown, [SyncRestoreValues(stage: .replacing), Self.offer], "the sheet never closes between them")
        XCTAssertEqual(flow.phase, .restored)
        XCTAssertEqual(app.script.authenticationReasons, [Self.replacing], "one press, one prompt")
        XCTAssertEqual(page.window.credentials.map(\.name), ["SYNTHETIC-ONE"], "the window has them too")
        XCTAssertFalse(page.values.isPairing)
        try await assertItIsFounded(with: [Self.one])
        // No upload is left to refresh the status after Later.
        await settle(app)
        XCTAssertNil(app.status?.restoredLibrary)

        // Nothing else opens, and it ends with the answer.
        page.model.perform(.createRecoveryKey)
        XCTAssertEqual(page.restore, Self.offer)
        page.restoring.recoveryKey.later()
        try await until("the sheet closes") { page.isWithoutSheet }
        XCTAssertNil(page.stage)
        try await until("the old library can go") { page.values.library?.oldLibrary == ["A"] }
        XCTAssertNil(page.window.errorMessage)
    }

    /// The offer goes on to the new key in the same sheet, and closes with it.
    func testTheNewKeyInItsSheet() async throws {
        try await library()
        let page = try await open()
        try await restore(page)
        page.restoring.recoveryKey.create()
        XCTAssertEqual(page.restore?.stage, .recoveryKey(.working))
        try await until("the key is shown") { page.newKey != nil }
        XCTAssertEqual(page.restore?.stage, page.stage.map(SyncRestoreValues.Stage.recoveryKey))
        page.restoring.recoveryKey.type(try XCTUnwrap(RecoveryKeyConfirmation.groups(of: page.newKey?.key.groupedText).last))
        page.restoring.recoveryKey.done()
        try await until("the sheet closes") { page.isWithoutSheet }
        XCTAssertNil(page.stage)
        try await until("the old library can go") { page.values.library?.oldLibrary == ["A"] }
        page.model.perform(.replaceRecoveryKey)
        XCTAssertNotNil(page.stage, "the next sheet can open")
        XCTAssertNil(page.restore)
    }

    /// **Close** of the new key's sheet is the last of it, and the key counts as not saved.
    func testClosingTheNewKey() async throws {
        try await library()
        let page = try await open()
        try await restore(page)
        page.restoring.recoveryKey.create()
        try await until("the key is shown") { page.newKey != nil }
        page.restoring.recoveryKey.close()
        XCTAssertNil(page.restore)
        try await until("nothing is open") { page.isWithoutSheet }
        try await until("nobody has saved it") { app.status?.recoveryKey?.isUnsaved == true }
        XCTAssertNil(page.values.library?.oldLibrary)
    }

    // MARK: The key

    /// Each says so below the field, and the same button tries again.
    func testAKeyThatOpensNothing() async throws {
        let a = try await library(), page = try await open()
        openSheet(page)
        let flow = try XCTUnwrap(app.devices.syncRestore)
        func assertSays(_ values: SyncRestoreValues, for text: String, line: UInt = #line) async throws {
            page.restoring.open(text)
            try await until("it says so", line: line) { page.restore == values }
            XCTAssertEqual(flow.key, text, "the person corrects it", line: line)
        }
        try await assertSays(.init(stage: .key(.typo)), for: "W38E")
        XCTAssertEqual(app.log.count(.listZones), 0, "a typo is said before anything is asked")
        try await assertSays(.init(stage: .key(.opensNothing)), for: BackupRecoveryKey.generate().groupedText)
        app.mac.transport.failNext(.scanZone, with: .notResponding)
        try await assertSays(.init(stage: .key(nil), failure: .stopped(.notResponding)), for: written.groupedText)
        var newer = try forgedEnvelope()
        newer.formatVersion = 2
        insert(newer)
        try await assertSays(.init(stage: .key(nil), failure: .stopped(.needsNewerVersion)), for: BackupRecoveryKey.generate().groupedText)
        a.clock.advance(by: 100)
        let end = try await replace(on: a)
        try await assertSays(.init(stage: .key(.replaced(end.createdAt))), for: written.groupedText)
        XCTAssertEqual(app.prompts, 0)
        page.restoring.cancel()
        XCTAssertTrue(page.isWithoutSheet)
        try assertNothingIsReplaced()
    }

    /// The key is the flow's alone, as long as it needs it: not in what the model follows, nor in what its values print.
    func testTheKeyIsNowhereElse() async throws {
        try await library()
        let page = try await open()
        openSheet(page)
        let flow = try XCTUnwrap(app.devices.syncRestore), text = written.groupedText
        func assertNoKeyIsPrinted(line: UInt = #line) throws {
            let followed = try XCTUnwrap(Mirror(reflecting: page.model).children.first { $0.label == "followed" }?.value, line: line)
            XCTAssertTrue(String(reflecting: followed).contains("restore:"), line: line)
            let printed = [followed, page.values, page.restore as Any, page.fork as Any, page.model.restoreSheet as Any, flow.phase]
                .map { String(reflecting: $0) }
            for text in [text, text.replacingOccurrences(of: "-", with: "")] {
                for printed in printed { XCTAssertFalse(printed.contains(text), line: line) }
            }
        }
        for _ in 0..<9 { flow.intervalPassed() }
        page.restoring.type(text)
        XCTAssertEqual(flow.key, text)
        flow.intervalPassed()
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld, "who types is there")
        await settle(app)
        try assertNoKeyIsPrinted()
        page.restoring.open(text)
        try await until("the library is there") { page.library != nil }
        await settle(app)
        try assertNoKeyIsPrinted()
        page.restoring.type("SYNTHETIC-LATE")
        XCTAssertEqual(flow.key, text, "the field is gone")
        page.restoring.cancel()
        XCTAssertEqual(flow.key, "")
        page.restoring.type(text)
        XCTAssertEqual(flow.key, "", "nothing holds it any more")
    }

    // MARK: A fork

    /// The person picks a side, and then one of the next fork. Nobody is authenticated for it, and a list counts only as it
    /// stands there.
    func testTwoForksInARow() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        let first = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        try await c.join(addedBy: a)
        try await a.coordinator.refresh()
        let second = try await fork(a, { try await a.rotate() }, { try await c.remove(b.admission) })
        let page = try await open()
        openSheet(page)
        page.restoring.open(written.groupedText)
        try await until("the lists are there") { page.fork != nil }
        XCTAssertNil(page.restore)
        XCTAssertNil(page.fork?.feedback)
        func names(_ lists: [SyncListChoice]) -> [[String]] { lists.map { $0.members.map(\.name) } }
        XCTAssertEqual(Set(names(page.lists)), [["A", "B", "C"], ["A", "B", "D"]])
        XCTAssertFalse(page.lists.flatMap(\.members).contains(where: \.isThisMac))
        XCTAssertEqual(page.values.isPairing, true)

        let earlier = page.lists, ofA = try XCTUnwrap(earlier.first { $0.id == first.0.digest })
        var other = ofA
        other.recoveryKeyChangers = ["SYNTHETIC"]
        page.model.chooseRestoreList(other)
        XCTAssertEqual(page.fork?.feedback, SyncConflictViewModel.changed, "the card showed something else")
        page.model.chooseRestoreList(ofA)
        page.model.chooseRestoreList(ofA)
        XCTAssertNil(page.fork?.feedback)
        try await until("the next lists are there") { page.fork != nil && page.lists != earlier }
        XCTAssertEqual(Set(names(page.lists)), [["A", "B", "C"], ["A", "C"]])
        XCTAssertNil(page.fork?.feedback, "each press counts once")
        page.model.chooseRestoreList(ofA)
        await settle(app)
        XCTAssertEqual(page.fork?.feedback, SyncConflictViewModel.changed, "it is a list of the earlier fork")
        page.model.chooseRestoreList(try XCTUnwrap(page.lists.first { $0.id == second.1.digest }))
        try await until("the library is there") { page.library?.macs == ["A", "C"] }
        XCTAssertEqual(app.prompts, 0)
        XCTAssertEqual(app.log.count(.scan), 1)
    }

    /// A choice that got no answer can be made again. **Cancel** in the chooser ends the restore.
    func testAChoiceWithoutAnAnswer() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        _ = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        let page = try await open()
        openSheet(page)
        page.restoring.open(written.groupedText)
        try await until("the lists are there") { page.fork != nil }
        let lists = page.lists
        try await interrupt(.gate)
        page.model.chooseRestoreList(lists[0])
        try await until("it says why") { page.fork?.feedback == Self.offline.notice }
        XCTAssertEqual(page.lists, lists)
        try await goOn(after: .gate)
        page.model.chooseRestoreList(lists[0])
        XCTAssertNotNil(page.model.restoreSheet)
        try await until("the library is there") { page.library != nil }
        page.model.closeRestoreSheet()

        openSheet(page)
        page.restoring.open(written.groupedText)
        try await until("the lists are there again") { page.fork != nil }
        page.model.closeRestoreSheet()
        XCTAssertTrue(page.isWithoutSheet)
        XCTAssertNil(app.devices.syncRestore)
        try assertNothingIsReplaced()
    }

    // MARK: Something changes

    func testAnotherMacWithTheSameCounts() async throws {
        let a = try await library(), page = try await open()
        try await openLibrary(page)
        XCTAssertEqual(page.library?.macs, ["A"])
        page.restoring.review()
        XCTAssertEqual(page.restore?.stage, .preview(Self.counts))
        a.clock.advance(by: 100)
        try await a.add(mac("B"))
        try await a.sync()
        page.restoring.restore()
        let library = SyncRestoreLibrary(macs: ["A", "B"], lastActive: a.clock.now())
        try await until("the same counts, with the new member") {
            page.restore?.stage == .preview(Self.counts, changedLibrary: library)
        }
        try assertNothingIsReplaced()
    }

    /// Between the preview and **Restore**: there is a new preview, and only what was drawn with that one restores it.
    func testAChangeThereAndOneHere() async throws {
        for isHere in [false, true] {
            try await startOver()
            let a = try await library(), page = try await open(), app = app!
            try await openPreview(page)
            let old = page.restoring
            if isHere {
                app.script.duringAuthentication = {
                    do { try self.create("SYNTHETIC-NEW", "synthetic-new", on: app.mac) } catch { XCTFail("\(error)") }
                }
            } else {
                try a.create("SYNTHETIC-TWO")
                try await a.sync()
            }
            old.restore()
            let counts = SyncRestoreCounts(replaced: isHere ? 2 : 1, added: isHere ? 1 : 2)
            let library = SyncRestoreLibrary(macs: ["A"], lastActive: a.clock.now())
            try await until("there is another preview") { page.restore == SyncRestoreValues(stage: .preview(counts, changedLibrary: library)) }
            app.script.duringAuthentication = nil
            old.restore()
            await settle(app)
            XCTAssertEqual(app.prompts, 1, "nobody saw that one with it")
            XCTAssertNil(try app.mac.vault.syncBinding())
            page.restoring.restore()
            try await until("it is restored") { page.restore == Self.offer }
            XCTAssertEqual(app.prompts, 2)
            XCTAssertEqual(try app.mac.credentials.count, counts.added)
        }
    }

    /// The person says no, or the system does. The same button asks again.
    func testAnAuthenticationThatDoesNotSucceed() async throws {
        try await library()
        let page = try await open()
        try await openPreview(page)
        let preview = SyncRestoreValues(stage: .preview(Self.counts))
        app.script.authenticationResults = [.cancelled, .failed]
        page.restoring.restore()
        try await until("it is back") { app.prompts == 1 && page.restore == preview }
        page.restoring.restore()
        try await until("it says why") {
            page.restore == SyncRestoreValues(stage: .preview(Self.counts), failure: .authenticationFailed)
        }
        try assertNothingIsReplaced()
        page.restoring.restore()
        try await until("it is restored") { page.restore == Self.offer }
        XCTAssertNil(page.window.errorMessage)
    }

    // MARK: The words

    func testEachFailureHasItsWords() {
        let expected: [(SyncRestoreFlow.Failure, SyncFailure?)] = [
            (.malformedKey, nil), (.doesNotOpen, nil), (.keyEnded(Date()), nil), (.needsNewerVersion, .stopped(.needsNewerVersion)),
            (.nothingToRestore, .other), (.notAuthenticated, .authenticationFailed), (.other, .other),
            (.refused(.devices(.accountUnavailable(.noAccount))), .refused(.device(.accountUnavailable(.noAccount)))),
            (.refused(.unreadable), .refused(.unreadable)), (.refused(.inLibrary), .refused(.other)),
            (.unavailable(.waiting(.accountChanged)), .stopped(.otherAccount)),
            (.unavailable(.waiting(.noAccount)), .refused(.device(.accountUnavailable(.noAccount)))),
            (.unavailable(.storageUnavailable), .other),
            (.failed(.stalePermit), Self.offline), (.failed(.networkUnavailable), Self.offline), (.failed(.timedOut), Self.offline),
            (.failed(.quotaExceeded), .stopped(.storageFull)), (.failed(.notResponding), .stopped(.notResponding)), (.failed(.other), .other),
            (.joining(.unavailable(.waiting(.accountChanged))), .stopped(.otherAccount)),
            (.joining(.failed(.stalePermit)), Self.offline), (.joining(.failed(.networkUnavailable)), Self.offline),
            (.joining(.needsUpdate), .stopped(.needsNewerVersion)), (.joining(.forkOpen([])), .other), (.joining(.libraryGone), .other),
        ]
        for (failure, words) in expected { XCTAssertEqual(SyncFailure(ofRestore: failure), words, "\(failure)") }
    }

    /// Without its credentials there is nothing to preview, and signed out of iCloud nothing to look through.
    func testAMacThatIsSignedOut() async throws {
        try await library()
        let page = try await open()
        openSheet(page)
        app.mac.backend.accountState = .noAccount
        await app.devices.accountMayHaveChanged()
        page.restoring.open(written.groupedText)
        let refusal = SyncFailure.refused(.device(.accountUnavailable(.noAccount)))
        try await until("it says so") { page.restore == SyncRestoreValues(stage: .key(nil), failure: refusal) }
        page.model.closeRestoreSheet()
        XCTAssertTrue(page.isWithoutSheet)
    }

    /// The services know something that the page has not heard of yet.
    func testWhenNoneBegins() async throws {
        try await library()
        let page = try await open(), pairing = try app.devices.beginSyncPairing()
        page.model.perform(.restore)
        XCTAssertTrue(page.isWithoutSheet)
        XCTAssertEqual(page.window.errorMessage, SyncFailure.refused(.other).notice.text)
        page.window.errorMessage = nil
        await pairing.cancel()

        app.mac.vault.endManagementSession()
        page.model.perform(.restore)
        XCTAssertTrue(page.isWithoutSheet)
        XCTAssertFalse(page.window.hasManagementSession, "the page locks")
        XCTAssertNil(page.window.errorMessage)
    }
}
