import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Delete Synced Library from iCloud…**, from its button to the end. A shares the library with C.
extension SyncSettingsViewModelTests {
    private static let asksToDelete = SyncQuestion(subject: .deleteLibrary)
    private static let asksToAuthenticate = SyncQuestion(subject: .deleteLibrary, isRunning: true, isAuthenticating: true)
    private static let deletes = SyncQuestion(subject: .deleteLibrary, isRunning: true)
    private static let didNotDelete = SyncQuestion(subject: .deleteLibrary, failure: offline)
    private static let deleteButton = "Delete Synced Library from iCloud…"

    private func delete(_ page: SyncTestPage) {
        page.model.perform(.deleteLibrary)
        page.model.perform(.confirm)
    }

    /// The library is gone, and with it nothing of this Mac's own.
    private func assertItIsDeleted(_ a: SyncServicesMac, _ page: SyncTestPage, _ own: [String], prompts: Int = 1, _ name: String = "",
                                   line: UInt = #line) async throws {
        try await until("it is in no library: \(name)", line: line) {
            page.values.state == .ended(.left) && page.question == nil && page.model.deletionState == .idle && page.model.libraryStep == nil
        }
        guard case .start(isEnabled: true, _)? = page.rows.last else { return XCTFail(name, line: line) }
        XCTAssertFalse(server.libraries.contains(Mac.libraryID), name, line: line)
        XCTAssertEqual(try a.mac.credentials, own, name, line: line)
        XCTAssertEqual(a.script.authenticationReasons, .init(repeating: "delete the synced library from iCloud", count: prompts), name, line: line)
        XCTAssertNil(page.window.errorMessage, name, line: line)
    }

    private func assertItIsStillThere(_ a: SyncServicesMac, _ page: SyncTestPage, _ name: String, line: UInt = #line) async throws {
        try await quiet(a, "nothing goes on: \(name)", line: line)
        XCTAssertNil(page.question, name, line: line)
        XCTAssertEqual(page.model.deletionState, .idle, name, line: line)
        XCTAssertEqual(page.groupButton(Self.deleteButton)?.isEnabled, true, name, line: line)
        XCTAssertTrue(server.libraries.contains(Mac.libraryID), name, line: line)
        XCTAssertEqual(a.log.count(.deleteZone), 0, name, line: line)
        XCTAssertEqual(try a.mac.vault.syncBinding()?.isMember, true, name, line: line)
        XCTAssertNil(page.window.errorMessage, name, line: line)
    }

    // MARK: From the button to the end

    func testTheLibraryIsDeletedFromTheButtonToTheEnd() async throws {
        let (a, page, others) = try await openLibrary(["C"]), own = try a.mac.credentials
        page.model.actions.perform(.deleteLibrary)
        page.model.actions.perform(.deleteLibrary)
        XCTAssertEqual(page.question, Self.asksToDelete)
        XCTAssertEqual(page.questionRow?.text, "Delete the synced library from iCloud? Every Mac keeps its own credentials.")
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Delete"])
        page.model.perform(.cancel)
        XCTAssertNil(page.question)
        page.model.perform(.confirm)
        try await assertItIsStillThere(a, page, "cancelled")
        XCTAssertEqual(a.prompts, 0, "nobody was asked anything")

        page.model.perform(.deleteLibrary)
        a.script.duringAuthentication = {
            XCTAssertEqual(page.question, Self.asksToAuthenticate)
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel"])
            page.model.perform(.confirm)
            page.model.perform(.deleteLibrary)
            page.model.perform(.leave)
            page.model.perform(.createRecoveryKey)
            XCTAssertEqual(page.question, Self.asksToAuthenticate, "one thing at a time")
            XCTAssertNil(page.stage)
        }
        let hold = a.hold(.deleteZone, at: .request)
        page.model.perform(.confirm)
        page.model.perform(.confirm)
        await hold.reached()
        XCTAssertEqual(page.question, Self.deletes)
        XCTAssertEqual(page.questionRow?.buttons, [], "that comes too late")
        page.model.perform(.cancel)
        page.model.perform(.confirm)
        page.model.perform(.leave)
        XCTAssertEqual(page.question, Self.deletes)
        await hold.release()
        try await assertItIsDeleted(a, page, own)
        XCTAssertEqual(a.log.count(.deleteZone), 1)
        await assertThrows(SyncTransportError.zoneMissing) { try await others[0].coordinator.refresh() }
    }

    /// The answer was lost, somebody else was faster, or sync cannot go on: it is deleted all the same.
    func testEachStateInWhichTheLibraryIsDeleted() async throws {
        let cases: [(name: String, make: @MainActor (SyncServicesMac, [Mac]) async throws -> Void)] = [
            ("the answer is lost", { a, _ in a.mac.transport.failNext(.deleteZone, with: .timedOut, after: 1) }),
            ("the zone is gone already", { [self] _, _ in server.deleteZone(Mac.libraryID) }),
            ("a freeze", { [self] a, others in
                insert(try await others[0].head(1_000, at: 9, digest: Mac.digest("other")))
                a.devices.screenDidUnlockOrWake()
                try await until("it is frozen") { a.status?.freeze != nil }
            }),
            ("an open fork", { [self] a, others in
                _ = try await fork(others[0], { try await others[0].rotate() }, { try await others[1].rotate() })
                a.devices.screenDidUnlockOrWake()
                try await until("the fork is here") { a.status?.freeze == .fork }
            }),
            ("a full iCloud", { [self] a, _ in
                a.log.onSend { _ in .init(error: .quotaExceeded, isSaved: false) }
                try a.mac.create("SYNTHETIC-NEW")
                try await until("it says so") { a.status?.isOverQuota == true }
            }),
        ]
        for (name, make) in cases {
            let (a, page, others) = try await openLibrary(["C", "D"])
            try await make(a, others)
            XCTAssertEqual(page.groupButton(Self.deleteButton)?.isEnabled, true, name)
            let own = try a.mac.credentials
            delete(page)
            try await assertItIsDeleted(a, page, own, name)
        }
    }

    // MARK: What goes wrong

    /// The question says why, and its answer tries again. What it said goes with the question.
    func testADeletionThatFails() async throws {
        let (a, page, _) = try await openLibrary(["C"]), own = try a.mac.credentials
        for closes in [true, false] {
            a.mac.transport.failNext(.deleteZone, with: .networkUnavailable)
            delete(page)
            try await until("it says why") { page.question == Self.didNotDelete }
            XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Delete"])
            await settle(a)
            XCTAssertEqual(page.question, Self.didNotDelete, "it waits for the person")
            a.mac.clock.advance(by: SyncTransportWait.standard)
            guard closes else { break }
            page.model.perform(.cancel)
            XCTAssertNil(page.question)
            page.model.perform(.deleteLibrary)
            XCTAssertEqual(page.question, Self.asksToDelete, "that was another one")
        }
        a.script.authenticationResults = [.cancelled, .failed]
        for failure in [SyncFailure.authenticationCancelled, .authenticationFailed] {
            page.model.perform(.confirm)
            XCTAssertEqual(page.question, Self.asksToAuthenticate, "the last failure is no news any more")
            try await until("it says why") { page.question == SyncQuestion(subject: .deleteLibrary, failure: failure) }
        }
        page.model.perform(.confirm)
        try await assertItIsDeleted(a, page, own, prompts: 5)
    }

    func testTheGateClosesDuringADeletion() async throws {
        let (a, page, _) = try await openLibrary(["C"]), hold = a.hold(.deleteZone, at: .request, ignoringCancel: true)
        delete(page)
        await hold.reached()
        a.mac.vault.deviceAccess.invalidateAccount()
        a.devices.updateSync()
        try await until("the gate is closed") { a.state == .waiting(.unknown) }
        XCTAssertEqual(page.question, Self.deletes)
        XCTAssertEqual(page.questionRow?.buttons, [])
        await hold.release()
        try await until("the deletion has stopped") { page.model.deletionState != .running }
        XCTAssertNotNil(page.question?.failure)
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel"])
        page.model.perform(.confirm)
        await settle(a)
        XCTAssertEqual(a.prompts, 1)
        XCTAssertNotNil(page.question?.failure)
        page.model.perform(.cancel)
        XCTAssertNil(page.question)
        XCTAssertEqual(page.model.deletionState, .idle)
    }

    func testADeletionFailsBeforeThePageReadsTheAccount() async throws {
        let (a, first, _) = try await openLibrary(["C"])
        a.mac.transport.failNext(.deleteZone, with: .networkUnavailable)
        let hold = a.hold(.libraryZones, at: .request)
        delete(first)
        await hold.reached()
        first.model.pageClosed()
        await hold.release()
        try await until("it failed without the page") { first.model.deletionState == .failed(.failed(.networkUnavailable)) }

        a.mac.vault.deviceAccess.invalidateAccount()
        a.devices.updateSync()
        try await until("the account is being checked") { a.state == .waiting(.unknown) }
        let page = try SyncTestPage(a)
        defer { page.model.pageClosed() }
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.values.state, .undetermined)
        XCTAssertEqual(page.question, Self.didNotDelete)
        try await until("the page has read") { page.values.state == .waiting(.unknown) }
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel"])
        XCTAssertTrue(page.questionRow?.text.hasSuffix(Self.offline.notice.text) == true)
        a.mac.openGate()
        a.devices.updateSync()
        try await until("the library is back") { a.status != nil }
        XCTAssertEqual(page.question, Self.didNotDelete)
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Delete"])
        XCTAssertEqual(a.prompts, 1)
    }

    /// The flow belongs to the services. Its failure can reach a page with a question of its own.
    func testTheAnswersGoToTheVisibleLeaveBeforeADeletionFailure() async throws {
        let (a, page, _) = try await openLibrary(["C"]), other = try await open(a)
        page.model.perform(.leave)
        a.mac.transport.failNext(.deleteZone, with: .networkUnavailable)
        delete(other)
        try await until("the failure is there too") { page.model.libraryQuestion == Self.didNotDelete }
        XCTAssertEqual(page.question, Self.asked)
        a.script.authenticationResults = [.cancelled]
        page.model.perform(.confirm)
        try await until("the Leave asked") { page.question?.failure == .authenticationCancelled }
        XCTAssertEqual(a.script.authenticationReasons.last, "leave sync")
        page.model.perform(.cancel)
        XCTAssertEqual(page.question, Self.didNotDelete)
        page.model.perform(.cancel)
        XCTAssertNil(page.question)
    }

    /// A deletion started in another window fails after this page has already lost its row.
    func testAnotherWindowsDeletionLosesItsRow() async throws {
        let (a, page, _) = try await openLibrary(["C"])
        a.script.duringAuthentication = {
            a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            await a.devices.accountMayHaveChanged()
            try? await self.until("sync has stopped") { a.state == .waiting(.accountChanged) }
            await self.settle(a)
        }
        let deletion = try XCTUnwrap(a.devices.syncDeletion)
        try await deletion.delete()
        await settle(a)
        XCTAssertEqual(page.values.state, .waiting(.accountChanged))
        XCTAssertNil(page.question)
        XCTAssertEqual(deletion.state, .idle)
    }

    /// Another account is signed in while the system asks. The question has lost its row by then, and the group says why.
    func testAnotherAccountUnderThePromptOfADeletion() async throws {
        let (a, page, _) = try await openLibrary(["C"])
        page.model.perform(.deleteLibrary)
        a.script.duringAuthentication = {
            a.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            await a.devices.accountMayHaveChanged()
            try? await self.until("sync has stopped") { a.state == .waiting(.accountChanged) }
        }
        page.model.perform(.confirm)
        try await until("the question closes") { page.question == nil && page.model.libraryStep == nil && page.model.deletionState == .idle }
        XCTAssertEqual(page.values.state, .waiting(.accountChanged))
        XCTAssertTrue(server.libraries.contains(Mac.libraryID))
        XCTAssertEqual(a.log.count(.deleteZone), 0)
        XCTAssertEqual(a.prompts, 1)
    }

    /// Another Mac removes this one, which then has no library to delete.
    func testThisMacIsRemovedUnderTheQuestionOfADeletion() async throws {
        for isFailed in [false, true] {
            let (a, page, others) = try await openLibrary(["C"]), name = "failed: \(isFailed)"
            if isFailed {
                a.mac.transport.failNext(.deleteZone, with: .networkUnavailable)
                delete(page)
                try await until("it says why") { page.question == Self.didNotDelete }
                a.mac.clock.advance(by: SyncTransportWait.standard)
            } else {
                page.model.perform(.deleteLibrary)
            }
            try await others[0].remove(a.mac.admission)
            a.devices.screenDidUnlockOrWake()
            try await until("the question closes: \(name)") {
                page.values.state == .ended(.removed) && page.model.libraryStep == nil && page.model.deletionState == .idle
            }
            XCTAssertNil(page.question, name)
            XCTAssertTrue(server.libraries.contains(Mac.libraryID), name)
        }
    }

    func testTheVaultsSessionEndsUnderTheQuestionOfADeletion() async throws {
        for isFailed in [false, true] {
            let (a, page, _) = try await openLibrary(["C"]), name = "failed: \(isFailed)"
            page.model.perform(.deleteLibrary)
            if isFailed {
                a.mac.transport.failNext(.deleteZone, with: .networkUnavailable)
                page.model.perform(.confirm)
                try await until("it says why") { page.question == Self.didNotDelete }
            }
            let prompts = a.prompts
            a.mac.vault.endManagementSession()
            page.model.perform(.confirm)
            XCTAssertNil(page.question, name)
            XCTAssertFalse(page.window.hasManagementSession, "the page locks: \(name)")
            XCTAssertEqual(page.model.deletionState, .idle, name)
            XCTAssertEqual(a.prompts, prompts, name)
        }
    }

    // MARK: Ways out

    /// Until the system has authenticated the person, any way out leaves the library alone, also if it says yes at that moment.
    /// From then on the deletion goes on, and the page shows it when it is there.
    func testEveryWayOutOfADeletion() async throws {
        for way in ["Cancel", "the page", "the session"] {
            let (a, page, _) = try await openLibrary(["C"]), own = try a.mac.credentials
            func leave() {
                switch way {
                case "Cancel": page.model.perform(.cancel)
                case "the page": page.model.pageClosed()
                default: page.window.hasManagementSession = false
                }
            }
            func comeBack() {
                switch way {
                case "Cancel": break
                case "the page": page.model.pageOpened(in: page.window)
                default: page.window.hasManagementSession = true
                }
            }
            page.model.perform(.deleteLibrary)
            leave()
            try await until("the question closes: \(way)") { page.question == nil }
            comeBack()
            try await assertItIsStillThere(a, page, "asked, \(way)")

            if way != "the session" {
                delete(page)
                leave()
                comeBack()
                try await assertItIsStillThere(a, page, "at once, \(way)")
                XCTAssertEqual(a.prompts, 0, "the system was not asked: \(way)")
            }
            var isCancelled = false
            a.script.duringAuthentication = {
                leave()
                for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
                isCancelled = Task.isCancelled
            }
            delete(page)
            try await until("the prompt is closed: \(way)") { isCancelled }
            a.script.duringAuthentication = nil
            comeBack()
            try await assertItIsStillThere(a, page, "the system asks, \(way)")
            XCTAssertEqual(a.prompts, 1, way)

            let hold = a.hold(.deleteZone, at: .request)
            delete(page)
            await hold.reached()
            leave()
            await settle(a)
            comeBack()
            XCTAssertEqual(page.question, Self.deletes, "it goes on: \(way)")
            await hold.release()
            try await assertItIsDeleted(a, page, own, prompts: 2, way)
        }
    }

    /// It ends while nobody looks. A failure waits for the next visit, or for the next session, and a library that is gone
    /// speaks for itself.
    func testADeletionThatEndsWithoutThePage() async throws {
        for (way, isDeleted) in [("the page", true), ("the page", false), ("the session", true), ("the session", false)] {
            let (a, page, _) = try await openLibrary(["C"]), own = try a.mac.credentials, name = "\(way), deleted: \(isDeleted)"
            // Without an answer it looks whether the library is still there.
            if !isDeleted { a.mac.transport.failNext(.deleteZone, with: .networkUnavailable) }
            let hold = a.hold(isDeleted ? .deleteZone : .libraryZones, at: .request)
            delete(page)
            await hold.reached()
            if way == "the page" { page.model.pageClosed() } else { page.window.hasManagementSession = false }
            await settle(a)
            await hold.release()
            try await until("it is over: \(name)") { page.model.deletionState != .running }
            await settle(a)
            XCTAssertEqual(page.model.deletionState, isDeleted ? .deleted : .failed(.failed(.networkUnavailable)), name)
            if way == "the page" { page.model.pageOpened(in: page.window) } else { page.window.hasManagementSession = true }
            if !isDeleted {
                XCTAssertEqual(page.question, Self.didNotDelete, name)
                await settle(a)
                XCTAssertEqual(page.question, Self.didNotDelete, "it waits for the person: \(name)")
                a.mac.clock.advance(by: SyncTransportWait.standard)
                page.model.perform(.confirm)
                page.model.perform(.confirm)
            }
            XCTAssertNotEqual(page.question, Self.asksToDelete, name)
            try await assertItIsDeleted(a, page, own, prompts: isDeleted ? 1 : 2, name)
        }
    }

    func testTheVaultsSessionEndsAfterTheDeletionWasSent() async throws {
        let (a, page, _) = try await openLibrary(["C"]), own = try a.mac.credentials
        let hold = a.hold(.deleteZone, at: .reply)
        delete(page)
        await hold.reached()
        XCTAssertFalse(server.libraries.contains(Mac.libraryID))
        a.mac.vault.endManagementSession()
        page.window.hasManagementSession = false
        await settle(a)
        await hold.release()
        try await until("it ends without the session") { page.model.deletionState == .deleted && a.state == .ended(.left) }
        try a.mac.vault.beginManagementSession(using: .accepted)
        page.window.hasManagementSession = true
        try await assertItIsDeleted(a, page, own)
    }

    /// The session ends before the deletion has had its turn, so nothing is deleted, and there is nothing to say.
    func testTheSessionEndsWhileADeletionWaitsForItsTurn() async throws {
        let (a, page, _) = try await openLibrary(["C"]), hold = a.hold(.fetchRecords, at: .request)
        let rotate = Task { try await a.sync.withCoordinator { try await $0.append { SyncJoinTestCase.rotation($0) } } }
        await hold.reached()
        delete(page)
        try await until("it waits") { page.model.deletionState == .running }
        XCTAssertEqual(page.question, Self.deletes)
        a.mac.vault.endManagementSession()
        await hold.release()
        _ = try await rotate.value
        try await until("the question closes") { page.question == nil && page.model.libraryStep == nil }
        try a.mac.vault.beginManagementSession(using: .accepted)
        try await assertItIsStillThere(a, page, "its turn")
    }
}
