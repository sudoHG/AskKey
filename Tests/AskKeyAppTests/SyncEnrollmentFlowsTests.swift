import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// `SyncEnrollmentMember` and `SyncEnrollmentJoin` together: against each other on two Macs, and beside each other on one,
/// which has cancelled a join and founds a library, or joins one. Synthetic values only.
final class SyncEnrollmentFlowsTests: SyncJoinTestCase {
    // MARK: On two Macs

    /// From the link that A shows to the Add that B finds, and to the plan, which waits for the head that A sends after it.
    /// Neither side's steps are the test's.
    func testAMacIsAddedAndFindsIt() async throws {
        for isFounded in [true, false] {
            let name = "founded: \(isFounded)", ownName = "Synthetic Mac", gate = SyncGate()
            try await start(isFounded: isFounded)
            _ = try a.mac.vault.createTextCredential(.init(name: "SYNTHETIC-A", value: "synthetic-value"), using: .accepted)
            a.log.onSend { batch in
                if batch.saves.contains(where: { $0.name.recordType == .head }), await self.hasAdd { await gate.pass() }
                return nil
            }
            defer { Task { await gate.open() } }
            await a.enrollment.start()
            try await pairWithAsFlow()
            try await confirm { try await self.a.enrollment.consent(allowRemote: true) }
            try assertItWaits(nil, name, by: ownName)

            await a.enrollment.pairing?.tick()
            try await until("A has added B: \(name)") { if case .added = self.a.enrollment.state { true } else { false } }
            guard case .added(let added) = a.enrollment.state else { return }
            await gate.arrived()
            try await pass(5 * 60)
            try assertItIs(.reading, nil, name, by: ownName)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.admission, added.admission.rawValue, name)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.libraryID, enrolled.libraryID.rawValue, name)
            XCTAssertEqual(a.script.authenticationReasons, ["add a Mac to sync"], name)
            XCTAssertEqual(b.script.authenticationReasons, ["join a synced library"], name)

            await gate.open()
            try await until("A has sent everything: \(name)") { await self.a.isIdle }
            let item = try a.mac.item("SYNTHETIC-A"), saves = a.log.saves
            let first = try XCTUnwrap(saves.firstIndex { $0.recordType == .head })
            if !isFounded { XCTAssertTrue(saves[..<first].contains(.item(item)), "a new library's first head lists it") }
            try await pass(5 * 60)
            try assertItIsPlanned(nil, name, by: ownName)
        }
    }

    /// Whether CloudKit has B's Add.
    private var hasAdd: Bool {
        guard let enrolled else { return false }
        return server.records(in: enrolled.libraryID).contains { $0.enrollmentTag == enrolled.enrollmentTag.rawValue }
    }

    // MARK: Founding after a cancelled join

    /// CloudKit says that there is no Add, or B leaves first. Then B founds a library with another Mac.
    func testFoundingWithAnotherMacAfterACancel() async throws {
        for hasAdd in [false, true] {
            let name = "added: \(hasAdd)"
            try await beginCancelled()
            let add = hasAdd ? try await add() : nil, count = scans
            await b.enrollment.start()
            XCTAssertEqual(b.enrollment.state, .pairing, name)
            XCTAssertGreaterThan(scans, count, "one that begins now: \(name)")
            XCTAssertNil(try stored, name)
            XCTAssertNil(try b.mac.vault.syncEnrollment(), name)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.state, hasAdd ? .left : nil, name)
            if let add {
                let isListed = try await isListed(add)
                XCTAssertFalse(isListed, name)
            }
            let c = try await idle("C"), pairing = try await SyncTestEnrollment(b, c, memberSide: XCTUnwrap(b.enrollment.pairing))
            let result = try await pairing.confirm { try await self.b.enrollment.consent(allowRemote: true) }
            await pairing.memberSide.tick()
            try await until("B has founded with C: \(name)") { if case .added = self.b.enrollment.state { true } else { false } }
            XCTAssertEqual(try b.mac.vault.syncBinding()?.libraryID, result.libraryID.rawValue, name)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.isMember, true, name)
            XCTAssertNotEqual(result.libraryID, Mac.libraryID, name)
        }
    }

    /// Without an answer, or while B cannot leave, nothing begins, and B says why. The cancelled join stays.
    func testWhatKeepsBFromFoundingAfterACancel() async throws {
        let cases: [(String, SyncEnrollmentMember.Obstacle, isAdded: Bool, () async throws -> Void)] = [
            ("no connection", .failed(.networkUnavailable), false, { self.b.mac.transport.failNext(.scanZone, with: .networkUnavailable) }),
            ("a newer version", .library(.needsNewerVersion), false, { _ = try await self.addWhatNeedsAnUpdate(below: false, sealed: false) }),
            ("a row that does not open", .enrollment(.unreadable), false, {
                try self.b.mac.vault.store.writeSyncTables { try $0.setState(.enrollment, Data("synthetic".utf8)) }
            }),
            ("an open fork", .library(.forkOpen), true, {
                try await self.add()
                try await self.fork(with: self.member("C"))
            }),
        ]
        for (name, obstacle, isAdded, prepare) in cases {
            try await beginCancelled()
            let before = try XCTUnwrap(stored)
            try await prepare()
            await b.enrollment.start()
            XCTAssertEqual(b.enrollment.state, .refused(obstacle), name)
            XCTAssertNil(b.devices.syncPairing, name)
            if obstacle != .enrollment(.unreadable) {
                XCTAssertEqual(try stored?.enrollment, before.enrollment, name)
                XCTAssertEqual(try stored?.isAdded, isAdded, name)
            }
            XCTAssertEqual(try b.mac.vault.syncBinding()?.state, .joining, name)
            b.enrollment.dismiss()
            XCTAssertEqual(b.enrollment.state, .idle, name)
        }
    }

    /// Without the management session B asks CloudKit nothing, and the cancelled join stays as it is.
    func testNoFoundingWithoutTheManagementSession() async throws {
        try await beginCancelled()
        let before = try stored, count = scans
        b.script.managementActive = false
        await b.enrollment.start()
        XCTAssertEqual(b.enrollment.state, .refused(.enrollment(.devices(.managementRequired))))
        try await rest()
        XCTAssertEqual(scans, count)
        XCTAssertEqual(try stored, before)
        XCTAssertEqual(links, 0)
    }

    /// The consent is over and the Add is there: B is on that library's list, which the person has to decide on first.
    func testNoFoundingWithoutAConsent() async throws {
        try await beginCancelled()
        advance(by: Self.day - 1)
        try await rest()
        try await add()
        advance(by: 1)
        await b.enrollment.start()
        XCTAssertEqual(b.enrollment.state, .refused(.enrollment(.unfinished)))
        try await rest()
        try assertItIsPlanned()
        XCTAssertEqual(b.log.count(.send), 0)
        XCTAssertEqual(links, 0)
    }

    /// The person closes the sheet while B still asks CloudKit. What it answers then opens no session.
    func testAnAnswerAfterTheSheetIsClosed() async throws {
        let closes: [(String, () async -> Void)] = [
            ("the person cancels", { await self.b.enrollment.cancel() }),
            ("the person closes the sheet", { self.b.enrollment.dismiss() }),
            ("management is locked", {
                self.b.script.managementActive = false
                await self.b.devices.managementSessionEnded()
                self.b.script.managementActive = true
            }),
        ]
        for (name, close) in closes {
            for hasAnswer in [true, false] {
                let name = "\(name), an answer: \(hasAnswer)"
                try await beginCancelled()
                let hold = b.hold(.scanZone, at: hasAnswer ? .reply : .request), start = Task { await self.b.enrollment.start() }
                await hold.reached()
                XCTAssertEqual(b.enrollment.state, .preparing, name)
                XCTAssertNil(b.devices.syncPairing, name)
                await close()
                XCTAssertEqual(b.enrollment.state, .idle, name)
                if !hasAnswer { b.mac.vault.deviceAccess.invalidateAccount() }
                await hold.release()
                await start.value
                XCTAssertEqual(b.enrollment.state, .idle, name)
                XCTAssertNil(b.devices.syncPairing, name)
                XCTAssertEqual(links, 0, name)
                XCTAssertEqual(try stored == nil, hasAnswer, name)
            }
        }
    }

    /// Another tap changes nothing while the first one waits. After a cancel it is one of its own, and only that one opens a
    /// session.
    func testASecondTapWhileBAsks() async throws {
        for isCancelled in [false, true] {
            let name = "cancelled: \(isCancelled)"
            try await beginCancelled()
            let count = scans, hold = b.hold(.scanZone), first = Task { await self.b.enrollment.start() }
            await hold.reached()
            if isCancelled { await b.enrollment.cancel() }
            var isOver = false
            let second = Task {
                await self.b.enrollment.start()
                isOver = true
            }
            try await until("the second tap is over, or waits as well: \(name)") { isOver != isCancelled && self.b.enrollment.state == .preparing }
            XCTAssertEqual(scans, count + 1, name)
            await hold.release()
            await first.value
            await second.value
            XCTAssertEqual(b.enrollment.state, .pairing, name)
            XCTAssertEqual(links, 1, name)
        }
    }

    /// The cards that B has published, one for each link that it showed.
    private var links: Int {
        let sender = b.mac.card.deviceID.text
        return inbox.sentEnvelopes.count { $0.sender == sender && $0.kind == Int64(MessageKind.cardPublication.rawValue) }
    }

    // MARK: The other flow's enrollment

    /// What a Mac keeps while it joins is no enrollment to the flow that adds one: it shows none, begins none and ends none.
    func testAJoinIsNothingToTheFlowThatAdds() async throws {
        try await beginWaiting()
        let before = try stored
        func assertItIsNothing(_ name: String) async throws {
            await settle(b)
            XCTAssertEqual(b.enrollment.state, .idle, name)
            await b.enrollment.resume()
            await b.enrollment.cancel()
            await assertThrows(DeviceMessengerError.sessionEnded) { try await self.b.enrollment.consent(allowRemote: true) }
            await b.enrollment.start()
            XCTAssertEqual(b.enrollment.state, .refused(.enrollment(.unfinished)), name)
            b.enrollment.dismiss()
            XCTAssertEqual(b.enrollment.state, .idle, name)
            XCTAssertEqual(b.script.authenticationReasons.count, 1, name)
        }
        try await assertItIsNothing("it waits")
        try await relaunch()
        try manage()
        try await assertItIsNothing("after a relaunch")
        // Then the member closes its own.
        try await passToDeadline(-Self.hour / 2)
        b.devices.screenDidUnlockOrWake()
        try await rest()
        try await assertItIsNothing("in the last hour")
        XCTAssertEqual(try stored, before)
        try assertItWaits()
        try await add()
        try await pass(5 * 60)
        try await assertItIsNothing("the Add is there")
        try assertItIsPlanned()
    }
}
