import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the person sees of a branch is what the choice follows, and the forks are decided in their order.
extension SyncFreezeTests {
    private func names(_ branch: SyncForkBranch) -> Set<String> { Set(branch.members.map(\.member.displayName)) }

    /// Stages these statements on `mac`, in this order, which the server hides from it.
    private func stage(_ statements: [SyncStatement], on mac: Mac) throws {
        try stage(statements.map { try record($0.recordName) }, on: mac)
    }

    /// The statement with another time in it, as anybody who holds the membership key can write it. Its signature does not
    /// verify.
    private func forged(_ statement: SyncStatement, _ index: UInt8, by mac: Mac) async throws -> SyncFetchedRecord {
        var bytes = statement.bytes
        let time = 1 + 1 + 16 + 4 + 32 + 32
        bytes[time + 7] ^= index
        let forged = try SyncStatement(bytes: bytes), membershipKey = try await mac.pass.keyring.membershipKey
        XCTAssertNotEqual(forged.digest, statement.digest)
        XCTAssertEqual(forged.predecessor, statement.predecessor)
        let key = SyncKeys.membershipRecordKey(membershipKey: membershipKey, libraryID: Mac.libraryID)
        return SyncFetchedRecord(type: .member, name: forged.recordName.text, formatVersion: 1, epoch: 0,
                                 body: try forged.sealed(membershipRecordKey: key), systemFields: Data())
    }

    /// The statements of a branch come in several windows, and forged ones before them fill as many as they like. The
    /// chooser shows the branch to its end, the choice follows no more than that, and one that was shown before the last
    /// statement came is shown again.
    func testTheChooserShowsWhatEveryWindowHolds() async throws {
        for (budget, forgeries) in [(1, 0), (1, 3), (SyncStagedRow.budget, 3)] {
            try await startOver()
            let fork = try await forked(), (b, c) = (fork.b, fork.c)
            c.budget = budget
            try await c.relaunch()
            server.withhold(from: "C") { $0.hasPrefix("s_") }
            let first = try await b.add(try mac("F")), second = try await b.add(try mac("G"))
            for index in 0..<forgeries { try stage([try await forged(first, UInt8(index + 1), by: b)], on: c) }
            try stage([first], on: c)
            try await c.coordinator.refresh()
            let shown = try await branch(fork.ofB, on: c)
            XCTAssertEqual(names(shown), ["A", "B", "C", "E", "F"], "budget \(budget), \(forgeries) forgeries")
            try stage([second], on: c)
            let now = try await branch(fork.ofB, on: c), other = try await branch(fork.ofA, on: c)
            XCTAssertEqual(names(now), ["A", "B", "C", "E", "F", "G"])
            XCTAssertEqual(names(other), ["A", "B", "C", "D"])
            await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await c.coordinator.choose(shown, using: .accepted) }
            XCTAssertNil(try c.vault.syncBinding()?.chosen)
            c.transport.failNext(.send, with: .other)
            try await c.coordinator.choose(now, using: .accepted)
            let chain = try await c.pass.chain
            XCTAssertEqual(chain.tip, second)
            XCTAssertEqual(chain.state.members, now.members)
            XCTAssertEqual(try c.setAside.count, forgeries)
        }
    }

    /// What the person saw is what counts: a branch that has grown since is shown again, and one without a fork is none.
    func testABranchThatChangedIsShownAgain() async throws {
        for isRemove in [false, true] {
            try await startOver()
            let fork = try await forked(), (a, b, c) = (fork.a, fork.b, fork.c), shown = try await branch(fork.ofB, on: c)
            if isRemove { try await b.remove(a.admission) } else { try await b.add(try mac("F")) }
            try await c.coordinator.refresh()
            let now = try await branch(fork.ofB, on: c)
            await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await c.coordinator.choose(shown, using: .accepted) }
            try await assertFreeze(.fork, on: c)
            XCTAssertNil(try c.vault.syncBinding()?.chosen)
            try await c.coordinator.choose(now, using: .accepted)
            await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await c.coordinator.choose(now, using: .accepted) }
        }
    }

    /// A follows its own side of a fork that B made, and the chain forks once more on that side, where one branch removes B.
    /// Choosing that one first would end the earlier fork, which nobody has decided.
    func testTheEarliestForkIsChosenFirst() async throws {
        let fork = try await forked(), (a, b, d) = (fork.a, fork.b, fork.d), target = try b.admission
        try await d.join(addedBy: a)
        try await a.coordinator.refresh()
        let (removal, _) = try await self.fork(a, { try await a.remove(target) }, { try await d.rotate() })
        try await a.coordinator.refresh()
        var forks = try await a.coordinator.openForks
        XCTAssertEqual(forks.map(\.predecessor), [fork.ofA.predecessor, removal.predecessor])
        let later = try await branch(removal, on: a)
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await a.coordinator.choose(later, using: .accepted) }
        let unchanged = try await a.coordinator.openForks
        XCTAssertEqual(unchanged, forks)
        XCTAssertNil(try a.vault.syncBinding()?.chosen)
        try await choose(fork.ofA, on: a)
        forks = try await a.coordinator.openForks
        XCTAssertEqual(forks.map(\.predecessor), [removal.predecessor])
        try await assertFreeze(.fork, on: a)
        try await choose(removal, on: a)
        try await assertFreeze(nil, on: a)
        XCTAssertEqual(try a.vault.syncBinding()?.chosen, [fork.ofA.digest.rawValue, removal.digest.rawValue])
    }

    /// While the Mac is frozen for another reason it rotates for nobody: here for a head that said more, and that it can no
    /// longer read.
    func testTheRotateWaitsForTheThaw() async throws {
        let fork = try await forked(), (a, c) = (fork.a, fork.c)
        c.transport.failNext(.send, with: .other)
        try await choose(fork.ofA, on: c)
        insert(try await a.head(at: 9, digest: Mac.digest("other")))
        try await c.coordinator.refresh()
        try c.damageHead(a.admission)
        try await c.coordinator.refresh()
        let pass = try await c.pass
        XCTAssertTrue(pass.owesRotation)
        XCTAssertEqual(pass.evidence, [:])
        try await assertFreeze(.ahead, on: c)
        XCTAssertEqual(pass.chain.tip, fork.ofA)
        insert(try await a.head())
        try await c.coordinator.refresh()
        try await assertFreeze(nil, on: c)
        let tip = try await c.pass.chain.tip
        XCTAssertEqual(tip.kind, .rotate)
    }

    /// B's head stands on a statement of the other side that an earlier window held. It says nothing about what is here, so
    /// it is not kept as B's last one.
    func testAHeadOnTheOtherSideIsNotKept() async throws {
        for budget in [SyncStagedRow.budget, 1] {
            try await startOver()
            let fork = try await forked(), (b, c) = (fork.b, fork.c)
            c.budget = budget
            try await c.relaunch()
            try await c.coordinator.refresh()
            try await choose(fork.ofA, on: c)
            server.withhold(from: "C") { $0.hasPrefix("s_") }
            let first = try await b.add(try mac("F")), second = try await b.add(try mac("G"))
            insert(try await b.head(at: first.position, digest: first.digest))
            try stage([first, second], on: c)
            try await c.coordinator.refresh()
            XCTAssertEqual(try c.stagedHeads, [])
            XCTAssertNil(try c.keptHead(b.admission), "budget \(budget)")
            try await assertFreeze(nil, on: c)
        }
    }

    /// A head that says more came with a fetch that did not end. It froze nobody, so it does not keep the Mac frozen once the
    /// fork is decided either, until a complete fetch has not brought what it says.
    func testAChoiceAfterAnIncompleteFetchEndsTheFreeze() async throws {
        let fork = try await forked(), (a, c) = (fork.a, fork.c)
        insert(try await a.head(at: 9, digest: Mac.digest("other")))
        c.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await c.coordinator.refresh() }
        let evidence = try await c.pass.evidence
        XCTAssertEqual(evidence, [try a.admission: .ahead])
        try await choose(fork.ofA, on: c, fetches: false)
        try await assertFreeze(nil, on: c)
        try await c.coordinator.refresh()
        try await assertFreeze(.ahead, on: c)
    }

    // MARK: The Rotate that follows

    /// The freeze over a head that says more cannot be stored, so the binding goes on saying that nothing is held back. The
    /// Rotate would still make a fork, whether that head came with the refresh or with the read of the append itself.
    func testTheRotateWaitsForAFreezeThatIsNotStored() async throws {
        for inAppend in [false, true] {
            try await startOver()
            let fork = try await forked(), (a, c) = (fork.a, fork.c), server = server, reads = SyncReadCount()
            try await choose(fork.ofA, on: c, fetches: false)
            let head = try await a.head(at: 9, digest: Mac.digest("other")), last = inAppend ? 2 : 1
            try await c.relaunch {
                SyncObservedReads(base: $0, starting: { _ in if reads.next() == last { server.insert(head, in: Mac.libraryID) } })
            }
            try c.fail(Mac.id("item"))
            do { try await c.coordinator.refresh() } catch { XCTAssertFalse(error is SyncTransportError) }
            XCTAssertEqual(reads.count, last)
            try await assertFreeze(nil, on: c)
            let evidence = try await c.pass.evidence
            XCTAssertEqual(evidence, [try a.admission: .ahead])
            XCTAssertEqual(statementCount, 5)
            try c.repair(Mac.id("item"))
            try await c.coordinator.refresh()
            try await assertFreeze(.ahead, on: c)
            insert(try await a.head())
            try await c.coordinator.refresh()
            try await assertFreeze(nil, on: c)
            XCTAssertEqual(statementCount, 6)
        }
    }

    /// Nobody has to ask for the fetch that brings the Rotate: the choice is a change, and the schedule starts one for it.
    func testTheScheduleBringsTheRotateAfterAChoice() async throws {
        let fork = try await forked(), c = fork.c, schedule = SyncSchedule(c.coordinator, vault: c.vault, clock: c.clock)
        func rests() async -> Bool {
            for _ in 0..<20 { await Task.yield() }
            let (isFetching, cycle, next) = await (schedule.isFetching, schedule.cycle, schedule.next)
            return !isFetching && cycle == nil && next.map { $0 > c.clock.now() } == true
        }
        await schedule.appLaunched()
        for count in [5, 6] {
            let end = ContinuousClock.now + .seconds(20)
            while !(await rests()) || statementCount < count {
                guard ContinuousClock.now < end else { return XCTFail("still waiting for \(count) statements") }
            }
            XCTAssertEqual(statementCount, count)
            if count == 5 { try await choose(fork.ofA, on: c, fetches: false) }
        }
        let tip = try await c.pass.chain.tip
        XCTAssertEqual(tip.kind, .rotate)
        try await assertFreeze(nil, on: c)
        await schedule.stop()
    }
}
