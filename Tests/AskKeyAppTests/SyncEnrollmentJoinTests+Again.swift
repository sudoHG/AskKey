import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// After a cancel, a Mac that has not found an Add is in no library for the person: it can join or found one at once. And
/// what else ends a join from outside.
extension SyncEnrollmentJoinTests {
    /// CloudKit says that there is no Add, or no library, and the new join goes on.
    func testJoiningAgain() async throws {
        for isFounded in [true, false] {
            for isOther in [false, true] {
                let name = "founded: \(isFounded), another library: \(isOther)"
                try await beginCancelled(isFounded: isFounded)
                let (count, first) = (scans, enrolled.transcript), other = SyncID(rawValue: Data(repeating: 9, count: 16))!
                try await pairAgain(libraryID: isOther ? other : Mac.libraryID)
                XCTAssertEqual(scans, count + 1, "one that begins now: \(name)")
                try await rest()
                XCTAssertNil(join.state, name)
                try await confirm()
                try assertItWaits(nil, name)
                XCTAssertNotEqual(enrolled.transcript, first, name)
                guard isFounded, !isOther else { continue }
                try await add()
                try await pass(5 * 60)
                try assertItIsPlanned(nil, name)
            }
        }
    }

    /// The Add of the first try is there after all, so the Leave goes first, and the new join after it.
    func testJoiningAgainAfterAnAdd() async throws {
        for relaunches in [false, true] {
            try await beginCancelled()
            let first = try await add()
            if relaunches {
                await quit()
                b.prepare { $0.failNext(.fetchRecords, with: .networkUnavailable) }
                await b.launch()
                try await rest()
                try assertItIs(.cancelled, .failed(.networkUnavailable))
                // Sync asks for nothing in the half minute after that.
                advance(by: 30)
                try manage()
            }
            try await pairAgain()
            var isListed = try await isListed(first)
            XCTAssertFalse(isListed)
            try await confirm()
            let second = try await add()
            try await pass(5 * 60)
            try assertItIsPlanned()
            isListed = try await self.isListed(second)
            XCTAssertTrue(isListed)
            XCTAssertEqual(b.script.authenticationReasons.count, 3, "two joins and one cancel")
        }
    }

    /// The same before B founds a library of its own.
    func testFoundingAfterACancel() async throws {
        for hasAdd in [false, true] {
            try await beginCancelled()
            let add = hasAdd ? try await add() : nil
            try await join.settleCancelledJoin()
            try await assertItEnded(hasAdd ? .left : nil)
            if let add {
                let isListed = try await isListed(add)
                XCTAssertFalse(isListed)
            }
            let made = b.log.count(.made), founding = try b.sync.newFounding(named: "B")
            let grant = try await b.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
            try await b.sync.found(founding, allowRemote: true, approvedBy: grant)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.isMember, true)
            try await rest(b, "the founder has uploaded", made: made + 1)
        }
    }

    /// The same before B reads any library for a restore.
    func testARestoreAfterACancel() async throws {
        for hasAdd in [false, true] {
            try await beginCancelled()
            let add = hasAdd ? try await add() : nil
            b.mac.transport.failNext(.scanZone, with: .networkUnavailable)
            let flow = try b.devices.beginSyncRestore { "\($0) \($1)" }
            flow.key = BackupRecoveryKey.generate().groupedText
            await flow.find()
            XCTAssertEqual(flow.phase, .key)
            XCTAssertEqual(flow.failure, .joining(.failed(.networkUnavailable)))
            XCTAssertNil(b.sync.reader)
            try await rest()
            try assertItIs(.cancelled, nil)
            advance(by: 30)
            await flow.find()
            XCTAssertEqual(flow.failure, .doesNotOpen)
            XCTAssertNotNil(b.sync.reader)
            if let add {
                let isListed = try await isListed(add)
                XCTAssertFalse(isListed)
            }
            flow.close()
            await b.sync.ended()
            try await assertItEnded(hasAdd ? .left : nil)
        }
    }

    /// Without an answer nothing begins, and the caller hears why.
    func testNoAnswerKeepsANewJoinFromBeginning() async throws {
        for (call, isLeaving) in [(InMemorySyncTransport.Call.scanZone, false), (.send, true)] {
            for error in [SyncTransportError.networkUnavailable, .timedOut, .accountUnavailable] {
                let name = "\(call) \(error)"
                try await beginCancelled()
                let add = isLeaving ? try await add() : nil
                b.mac.transport.failNext(call, with: error)
                await assertThrows(error) { try await self.pairAgain() }
                try await rest()
                XCTAssertNil(b.devices.syncPairing, name)
                XCTAssertEqual(b.script.authenticationReasons.count, 2, name)
                // The Leave goes by itself later.
                if let add {
                    try await pass(5 * 60)
                    try await assertItEnded(.left, name)
                    let isListed = try await isListed(add)
                    XCTAssertFalse(isListed, name)
                } else {
                    try assertItIs(.cancelled, nil, name)
                    advance(by: 30)
                    try await pairAgain()
                }
            }
        }
    }

    /// Nor does anything begin over an Add that only a newer version reads. This Mac may be on that list.
    func testNoNewJoinOverWhatNeedsAnUpdate() async throws {
        for (below, sealed) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "below: \(below), sealed: \(sealed)"
            try await beginCancelled()
            let good = try await addWhatNeedsAnUpdate(below: below, sealed: sealed)
            await assertThrows(SyncCoordinatorError.needsNewerVersion) { try await self.join.settleCancelledJoin() }
            try await rest()
            try assertItIs(.cancelled, nil, name)
            // As once the App has been updated.
            insert(good)
            try await join.settleCancelledJoin()
            try await assertItEnded(.left, name)
        }
    }

    /// The consent is over and the Add is there: B is in that library's list, which the person has to decide on first.
    func testNoNewJoinWithoutAConsent() async throws {
        try await beginCancelled()
        advance(by: Self.day - 1)
        try await rest()
        try await add()
        advance(by: 1)
        await assertRefused(.unfinished) { try await self.pairAgain() }
        try await rest()
        try assertItIsPlanned()
        XCTAssertEqual(b.log.count(.send), 0)
    }

    /// A join that nobody has cancelled is not given up for another one.
    func testNoSecondJoin() async throws {
        try await beginWaiting()
        let before = try stored
        await enrollment.memberSide.tick()
        await assertRefused(.unfinished) { try await self.pairAgain() }
        try await add()
        try await pass(5 * 60)
        await assertRefused(.unfinished) { try await self.pairAgain() }
        XCTAssertEqual(try stored?.enrollment.transcript, before?.enrollment.transcript)
        try assertItIsPlanned()
    }

    /// The window closes while the first try is still being settled, so nothing begins after it.
    func testANewJoinIsGivenUpWhileItSettles() async throws {
        try await beginCancelled()
        let hold = b.hold(.scanZone, ignoringCancel: true)
        let again = Task { try await self.pairAgain() }
        await hold.reached()
        again.cancel()
        await hold.release()
        do {
            try await again.value
            XCTFail("it began")
        } catch {}
        XCTAssertNil(b.devices.syncPairing)
        XCTAssertNil(b.join.pairing?.isOpen == true ? b.join.pairing : nil)
    }

    // MARK: What a former membership left

    /// B was a member before. What it kept of that time stays, whatever becomes of the new join.
    func testAFormerMemberJoinsAgain() async throws {
        for ends in ["not added", "cancelled", "left"] {
            try await start()
            // Another library, which B leaves again.
            let earlier = SyncID(rawValue: Data(repeating: 9, count: 16))!
            let founding = SyncFounding(libraryID: earlier, founder: b.mac.member, userRecordName: Mac.account)
            let grant = try await b.mac.authorization.grant([founding.operation], in: earlier, reason: "synthetic")
            try await b.sync.found(founding, allowRemote: true, approvedBy: grant)
            try await rest(b, "it has uploaded its credentials")
            _ = try b.mac.vault.createTextCredential(.init(name: "SYNTHETIC-UNSENT", value: "synthetic-value"), using: .accepted)
            try b.mac.vault.store.writeSyncTables { try $0.endBinding(.removed) }
            b.sync.compare()
            try await until("it has ended") { self.b.state == .ended(.removed) }
            let kept = { try self.b.mac.rows().filter { row in self.earlierTables.contains { row.hasPrefix($0) } } }, rows = try kept()
            XCTAssertGreaterThan(rows.count, 4)

            try await pairAgain()
            try await confirm()
            XCTAssertEqual(try kept(), rows, ends)
            switch ends {
            case "not added": try await passToDeadline(5 * 60)
            case "cancelled":
                try await cancel()
                try await passToDeadline(5 * 60)
            default:
                try await add()
                try await pass(5 * 60)
                try await cancel()
            }
            try await until("the join is over: \(ends)") { try self.stored == nil && self.join.state == nil }
            XCTAssertEqual(try kept(), rows, ends)
        }
    }

    private var earlierTables: [String] { ["sync_records", "sync_outbound", "sync_held", "sync_exposures", "credentials", "credential_"] }

    // MARK: From outside

    /// An identity reset and a local erase delete whatever the join has stored.
    func testAResetAndAnErase() async throws {
        for isErase in [false, true] {
            for steps in 0..<3 {
                let name = "erase: \(isErase), \(steps)"
                try await beginWaiting()
                if steps > 0 {
                    try await add()
                    try await pass(5 * 60)
                    try assertItIsPlanned(nil, name)
                }
                if steps > 1 {
                    b.mac.transport.failNext(.send, with: .networkUnavailable)
                    try await cancel()
                    try await rest()
                    XCTAssertNotNil(try b.mac.stored, name)
                }
                let events = b.log.events
                if isErase { try await b.erase() } else {
                    b.devices.identityBecameUnusable()
                    let isReset = await b.devices.resetIdentity()
                    XCTAssertTrue(isReset, name)
                }
                await settle(b)
                try await until("it has let go: \(name)") { self.join.state == nil }
                if !isErase {
                    XCTAssertNil(try stored, name)
                    XCTAssertNil(try b.mac.stored, name)
                    XCTAssertEqual(try b.mac.rows().filter { $0.hasPrefix("sync_") && !$0.hasPrefix("sync_state") }, [], name)
                }
                b.devices.screenDidUnlockOrWake()
                advance(by: Self.day)
                await settle(b)
                XCTAssertEqual(b.log.events.filter { $0 != .cancel }, events.filter { $0 != .cancel }, name)
            }
        }
    }
}
