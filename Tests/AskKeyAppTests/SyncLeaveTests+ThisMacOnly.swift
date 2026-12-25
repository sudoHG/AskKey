import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Where sync cannot go on, it ends on this Mac alone: with the same system authentication, and without a statement, a send
/// or a fetch. After it this Mac can found or join another library.
extension SyncLeaveTests {
    private struct Case {
        let cause: SyncLeaveCause
        var leavesEntry = true
        /// What a founding or a join after it runs in.
        var account = Mac.account
        let make: @MainActor (SyncServicesMac, [Mac]) async throws -> Void
    }

    private static let other = "synthetic-other"

    private var cases: [Case] {
        [
            Case(cause: .otherAccount, account: Self.other) { c, _ in
                c.mac.backend.accountState = .available(userRecordName: Self.other)
                await c.devices.accountMayHaveChanged()
            },
            Case(cause: .noAccount) { c, _ in
                c.mac.backend.accountState = .noAccount
                await c.devices.accountMayHaveChanged()
            },
            Case(cause: .storageFull) { c, _ in
                c.log.onSend { _ in .init(error: .quotaExceeded, isSaved: false) }
                try c.mac.create("SYNTHETIC-NEW")
            },
            Case(cause: .needsNewerVersion) { [self] c, others in
                var newer = try record(try await others[0].rotate().recordName)
                newer.formatVersion = 2
                insert(newer)
                c.devices.screenDidUnlockOrWake()
            },
            Case(cause: .counterMarkRefused) { c, _ in
                c.mac.library.keys.deviceItems[.syncWriterMark] = Data([0])
                c.devices.screenDidUnlockOrWake()
            },
            Case(cause: .frozen) { [self] c, others in
                insert(try await others[0].head(1_000, at: 9, digest: Mac.digest("other")))
                c.devices.screenDidUnlockOrWake()
            },
            Case(cause: .libraryGone, leavesEntry: false) { [self] c, _ in
                server.deleteZone(Mac.libraryID)
                c.devices.screenDidUnlockOrWake()
            },
            Case(cause: .unreadable) { c, _ in
                try c.mac.vault.store.writeSyncTables { try $0.setState(.binding, Data([0])) }
                c.sync.compare()
            }
        ]
    }

    /// C in the state of `stop`, with a credential of A's that agents may use.
    private func stopped(_ stop: Case) async throws -> (c: SyncServicesMac, others: [Mac]) {
        try await closeServices()
        try await startOver()
        let (c, others) = try await launched(), leaving = try leaving(c)
        try c.mac.set("SYNTHETIC-A", .allowed)
        try await rest(c, "it has synced")
        try await stop.make(c, others)
        try await until("sync cannot go on: \(stop.cause)") { leaving.way == .onThisMacOnly(stop.cause) }
        await settle(c)
        return (c, others)
    }

    // MARK: Ending

    /// Each state ends with one prompt. The credentials stay as they are, also what a freeze has lowered, and nothing is
    /// asked of CloudKit.
    func testEachStateEndsOnThisMac() async throws {
        for stop in cases {
            let (c, _) = try await stopped(stop), leaving = try leaving(c), name = "\(stop.cause)"
            let review = await leaving.review()
            XCTAssertEqual(review, SyncLeaveReview(way: .onThisMacOnly(stop.cause), leavesEntry: stop.leavesEntry, lastMember: nil), name)
            let before = statements, calls = c.log.events.filter { ![.cancel, .returned].contains($0) }, own = try c.mac.credentials
            let mark = c.mac.library.keys.deviceItems[.syncWriterMark]
            XCTAssertEqual(own.contains("SYNTHETIC-A = synthetic-value, allowed"), stop.cause != .frozen, name)
            c.script.authenticationResults = [.cancelled]
            await assertThrows(DeviceIdentityError.authenticationCancelled) { try await leaving.begin() }
            XCTAssertEqual(leaving.way, .onThisMacOnly(stop.cause), name)

            try await leaving.begin()
            XCTAssertEqual(leaving.state, .endedOnThisMac(leavesEntry: stop.leavesEntry), name)
            try await until("it has ended: \(name)") { c.state == (stop.cause == .unreadable ? .noLibrary : .ended(.left)) }
            await settle(c)
            XCTAssertEqual(try c.mac.credentials, own, name)
            XCTAssertNil(try c.mac.stored, name)
            XCTAssertEqual(statements, before, name)
            XCTAssertEqual(c.log.events.filter { ![.cancel, .returned].contains($0) }, calls, name)
            XCTAssertEqual(c.script.authenticationReasons, .init(repeating: ManagementAuthenticationAction.leaveSync.reasonKey, count: 2), name)
            XCTAssertEqual(c.mac.library.keys.deviceItems[.syncWriterMark], stop.cause == .counterMarkRefused ? nil : mark, name)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name)
        }
    }

    /// Where sync cannot go on, a local erase has nobody to tell. It asks nothing of CloudKit and does not wait, or this would
    /// not end: the clock here stands still.
    func testAnEraseInEachStateTriesNoLeave() async throws {
        for stop in cases {
            let (c, _) = try await stopped(stop), before = statements, name = "\(stop.cause)"
            let calls = c.log.events.filter { ![.cancel, .returned].contains($0) }
            c.leavesBeforeErase()
            try await c.erase()
            XCTAssertNil(c.mac.library.keys.appKey, name)
            XCTAssertEqual(statements, before, name)
            XCTAssertEqual(c.log.events.filter { ![.cancel, .returned].contains($0) }, calls, name)
        }
    }

    /// The only member leaves no entry anywhere, also where no coordinator runs that could say so.
    func testTheOnlyMemberLeavesNoEntry() async throws {
        for account in [CloudKitAccountState.noAccount, .available(userRecordName: Self.other)] {
            try await closeServices()
            try await startOver()
            let a = try await launch(on: synced(["A"])[0]), leaving = try leaving(a)
            a.mac.backend.accountState = account
            await a.devices.accountMayHaveChanged()
            try await until("sync cannot go on") { if case .onThisMacOnly = leaving.way { true } else { false } }
            XCTAssertNil(a.sync.running)
            let review = await leaving.review()
            XCTAssertFalse(review.leavesEntry)
            try await leaving.begin()
            XCTAssertEqual(leaving.state, .endedOnThisMac(leavesEntry: false))
        }
    }

    /// The library is gone, and then there is no connection either. It stays gone until a fetch succeeds.
    func testALibraryThatIsGoneWithoutAConnection() async throws {
        let (c, _) = try await launched(), leaving = try leaving(c), schedule = try XCTUnwrap(c.sync.running?.schedule)
        /// One that still runs would answer the trigger, and its error may be the one before.
        func fetch(_ error: SyncTransportError?) async throws {
            try await until("nothing runs") { await !schedule.isFetching }
            let count = c.log.count(.returned)
            c.log.fetchError = error
            c.mac.clock.advance(by: 3_600)
            c.devices.screenDidUnlockOrWake()
            try await until("it has asked: \(String(describing: error))") { c.log.count(.returned) > count }
            try await until("nothing runs") { await !schedule.isFetching }
            await settle(c)
        }
        for error in [SyncTransportError.zoneMissing, .networkUnavailable, .timedOut] {
            try await fetch(error)
            try await until("the library is gone: \(error)") { leaving.way == .onThisMacOnly(.libraryGone) }
        }
        try await fetch(nil)
        try await until("it is there again") { leaving.way == .leave }
    }

    /// The account is back while the system asks, so a Leave could go now. The person has confirmed an end on this Mac only, and
    /// gets that one, also with a second try.
    func testAnAccountThatComesBackMeanwhile() async throws {
        let stop = try XCTUnwrap(cases.first { $0.cause == .noAccount })
        for isStored in [true, false] {
            let (c, _) = try await stopped(stop), leaving = try leaving(c), before = statements, name = "stored: \(isStored)"
            c.script.duringAuthentication = {
                c.mac.backend.accountState = .available(userRecordName: Mac.account)
                await c.devices.accountMayHaveChanged()
                c.mac.clock.advance(by: 120)
                for _ in 0..<2_000 where leaving.way != .leave { try? await Task.sleep(for: .milliseconds(5)) }
                guard !isStored else { return }
                try? c.mac.execute("CREATE TRIGGER synthetic BEFORE INSERT ON sync_state BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
            }
            try await leaving.begin()
            XCTAssertNotNil(c.sync.running, name)
            if !isStored {
                XCTAssertEqual(leaving.way, .leave, name)
                XCTAssertEqual(leaving.state, .stopped(.failed(.other)), name)
                try c.mac.execute("DROP TRIGGER synthetic")
                leaving.tryAgain()
                try await until("it has tried again: \(name)") { leaving.state != .stopped(.failed(.other)) }
            }
            XCTAssertEqual(leaving.state, .endedOnThisMac(leavesEntry: true), name)
            await settle(c)
            XCTAssertEqual(statements, before, name)
            assertOnePrompt(c, name)
        }
    }

    /// Nothing of the person's choice waits for a library that is not there any more.
    func testAPermissionAfterAFreeze() async throws {
        let stop = try XCTUnwrap(cases.first { $0.cause == .frozen }), (c, _) = try await stopped(stop)
        try await leaving(c).begin()
        XCTAssertTrue(try c.mac.credentials.contains("SYNTHETIC-A = synthetic-value, ask"))
        try c.mac.set("SYNTHETIC-A", .allowed)
        XCTAssertTrue(try c.mac.credentials.contains("SYNTHETIC-A = synthetic-value, allowed"))
    }

    // MARK: What follows

    /// This Mac founds a library of its own after each of them, and everything it has reaches CloudKit, with the permission
    /// that it has here. After a refused counter mark it could send nothing otherwise.
    func testAFoundingAfterIt() async throws {
        for stop in cases {
            let (c, _) = try await stopped(stop), name = "\(stop.cause)"
            try await leaving(c).begin()
            c.log.onSend(nil)
            c.mac.backend.accountState = .available(userRecordName: stop.account)
            await c.devices.accountMayHaveChanged()
            c.mac.clock.advance(by: 120)
            let library = SyncID(rawValue: Data(repeating: 9, count: 16))!, count = try c.mac.credentials.count
            let founding = SyncFounding(libraryID: library, founder: c.mac.member, userRecordName: stop.account)
            let grant = try await c.mac.authorization.grant([founding.operation], in: library, reason: "synthetic")
            try await c.sync.found(founding, allowRemote: true, approvedBy: grant)
            try await until("everything is uploaded: \(name)") {
                self.server.records(in: library).count { $0.name.hasPrefix("i_") } == count
            }
            XCTAssertEqual(try c.mac.vault.syncBinding()?.isMember, true, name)
        }
    }

    /// The old entry keeps this Mac out of the same library. Once another member has removed it, it can be added again.
    func testAJoinAfterIt() async throws {
        for stop in cases where ![.needsNewerVersion, .frozen, .libraryGone, .otherAccount].contains(stop.cause) {
            let (c, others) = try await stopped(stop), name = "\(stop.cause)", a = others[0]
            let members = try await a.pass.chain.state.members
            let admission = try XCTUnwrap(members.first { $0.member.displayName == "C" }).digest
            try await leaving(c).begin()
            await c.quit()
            var refusal = try await a.coordinator.refusalToAdd(c.mac.card, reads: true)
            XCTAssertEqual(refusal, .alreadyMember, name)
            try await a.remove(SyncRemovalOrder(target: admission, exposure: .replacedOrReset))
            refusal = try await a.coordinator.refusalToAdd(c.mac.card, reads: true)
            XCTAssertNil(refusal, name)
            c.mac.openGate()
            c.mac.stay += 1
            try await a.add(c.mac)
            try await c.mac.join(addedBy: a)
            XCTAssertEqual(try c.mac.vault.syncBinding()?.isMember, true, name)
        }
    }
}
