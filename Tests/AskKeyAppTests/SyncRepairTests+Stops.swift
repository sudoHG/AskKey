import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A repair without an answer, one that gives way, and a stop anywhere.
extension SyncRepairTests {
    // MARK: Lost answers

    /// CloudKit has the repaired record or not, and the answer is lost. The hour has begun all the same. After it A tries
    /// again, meets its own record if there is one, and that is the end.
    func testARepairWithoutAnAnswerIsTriedOnceMoreAfterItsHour() async throws {
        for how in Damage.allCases {
            for isSaved in [false, true] {
                try await startOver()
                let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], what = "\(how), saved: \(isSaved)"
                damage(subject, how)
                a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
                for _ in 0..<3 {
                    try await a.sync()
                    a.clock.advance(by: 1_000)
                }
                XCTAssertEqual(subject.sends, [1, 0], what)
                var status = try await a.status
                XCTAssertEqual([status.repairCount, status.waitingCount, status.repeatedRepairCount], [1, 0, 0], what)
                a.clock.advance(by: 600)
                // Nobody has damaged it again.
                status = try await a.status
                XCTAssertEqual(status.repeatedRepairCount, 0, what)
                for _ in 0..<3 {
                    try await a.sync()
                    a.clock.advance(by: 3_600)
                }
                XCTAssertEqual(subject.sends, [2, 0], what)
                status = try await a.status
                XCTAssertEqual([status.repairCount, status.repeatedRepairCount], [0, 0], what)
                try await assertWhole(subject, what)
                try await assertSame(macs, Self.shown, what)
                XCTAssertEqual(subject.sends, [2, 0], what)
            }
        }
    }

    /// Where the next fetch brings the repaired record after all, that is the answer, and a damage after the hour is counted.
    func testAFetchConfirmsARepairWithoutAnAnswer() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0]
        a.leavesOutOwnSaves = false
        damage(subject, .deleted)
        a.transport.failNext(.send, with: .timedOut, after: 1)
        for _ in 0..<2 { try await a.sync() }
        a.clock.advance(by: 3_600)
        try await a.sync()
        XCTAssertEqual(subject.sends, [1, 0])
        damage(subject, .rolledBack)
        try await a.coordinator.refresh()
        let status = try await a.status
        XCTAssertEqual([status.repairCount, status.repeatedRepairCount], [1, 1])
        try await a.send()
        XCTAssertEqual(subject.sends, [2, 0])
        try await assertSame(subject.macs, Self.shown)
    }

    /// Until CloudKit is known to have the version under the epoch of a repair, or a later one, the record may be under that
    /// epoch, so the epoch is in use.
    func testTheEpochOfARepairWithoutAnAnswerIsInUse() async throws {
        for isSaved in [false, true] {
            for endsWithANewerVersion in [false, true] {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = try a.create(Self.one)
                a.leavesOutOwnSaves = true
                try await assertSame(macs)
                try await a.rotate()
                try await assertSame(macs)
                func inUse() throws -> Set<UInt32> { try a.vault.syncWrapEpochs(libraryID: Mac.libraryID).items }
                XCTAssertEqual(try inUse(), [1])
                server.deleteRecord(named: SyncRecordName.item(id).text, in: Mac.libraryID)
                a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
                try await a.sync()
                XCTAssertEqual(try inUse(), [1, 2])
                if endsWithANewerVersion {
                    try await b.sync()
                    try b.change(Self.one, to: "synthetic-second")
                    try await b.sync()
                } else {
                    a.clock.advance(by: 3_600)
                }
                try await a.sync()
                XCTAssertEqual(try inUse(), [2], "saved: \(isSaved)")
                try await assertSame(macs)
                // Nothing keeps the second one once the record is under the third.
                try await a.rotate()
                try await assertSame(macs)
                let there = try await onServer(id, for: a)
                insert(try await a.sealed(try XCTUnwrap(there), epoch: 3))
                try await assertSame(macs)
                XCTAssertEqual(try inUse(), [3], "saved: \(isSaved)")
            }
        }
    }

    /// The record to replace is gone when the repair comes, so the next one creates it.
    func testARepairWhoseRecordIsGoneCreatesItAfterTheHour() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0]
        damage(subject, .rolledBack)
        try await a.coordinator.refresh()
        damage(subject, .deleted)
        XCTAssertNotNil(try a.vault.syncServerRecord(itemID: subject.id))
        try await a.send()
        XCTAssertNil(try a.vault.syncServerRecord(itemID: subject.id))
        XCTAssertEqual(subject.sends, [1, 0])
        try await a.sync()
        XCTAssertEqual(subject.sends, [1, 0])
        a.clock.advance(by: 3_600)
        try await a.sync()
        XCTAssertEqual(subject.sends, [2, 0])
        try await assertWhole(subject)
        try await assertSame(subject.macs, Self.shown)
    }

    /// A server that saves over anything. A's repair goes over what B has written meanwhile, which B puts back.
    func testAServerThatIgnoresChangeTagsEndsWithTheNewestVersion() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], b = macs[1]
            server.ignoresChangeTags = true
            damage(subject, how)
            try await a.coordinator.refresh()
            try b.change(Self.one, to: "synthetic-third")
            try await b.sync()
            subject.logs[1].clear()
            try await a.send()
            XCTAssertEqual(subject.sends, [1, 0])
            for _ in 0..<4 {
                for mac in macs { try await mac.sync() }
                advance(macs, by: 3_600)
            }
            XCTAssertEqual(subject.sends, [1, 1], "\(how)")
            try await assertSame(macs, ["\(Self.one) = synthetic-third, ask"], "\(how)")
        }
    }

    // MARK: Giving way

    /// A repair whose body is an upload ends for a Hide, as any upload does. It has had its hour, so it goes after that.
    func testARepairGivesWayToAHide() async throws {
        let subject = try await subject("A", "B", value: large()), a = subject.macs[0], log = subject.logs[0]
        let other = try a.create("SYNTHETIC-OTHER", permission: .allowed)
        try await assertSame(subject.macs)
        log.clear()
        damage(subject, .deleted)
        try await a.coordinator.refresh()
        let hold = a.transport.holdNext(.send, at: .request), coordinator = a.coordinator!
        let turn = Task { try await coordinator.sendBatch() }
        await hold.reached()
        try a.set("SYNTHETIC-OTHER", .hidden)
        await a.coordinator.noteChange()
        await hold.cancelled()
        _ = try await turn.value
        try await a.send()
        XCTAssertEqual(log.items, [[subject.name], [.item(other)]])
        try await a.sync()
        XCTAssertEqual(log.items.count, 2)
        a.clock.advance(by: 3_600)
        try await a.sync()
        XCTAssertEqual(log.items, [[subject.name], [.item(other)], [subject.name]])
        try await assertWhole(subject)
        try await assertSame(subject.macs)
    }

    // MARK: Stops

    /// The gate closes while CloudKit works on the repair, and opens again before the answer: the answer changes nothing
    /// here. The hour has begun.
    func testAnAnswerUnderAPermitThatEndedChangesNothing() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), a = subject.macs[0]
            damage(subject, how)
            try await a.coordinator.refresh()
            let hold = a.transport.holdNext(.send, ignoringCancel: true), coordinator = a.coordinator!
            let turn = Task { try await coordinator.sendBatch() }
            await hold.reached()
            a.reopenGate()
            await hold.release()
            _ = try? await turn.value
            var status = try await a.status
            XCTAssertEqual(status.repairCount, 1, "\(how)")
            try await a.sync()
            XCTAssertEqual(subject.sends, [1, 0], "\(how)")
            a.clock.advance(by: 3_600)
            for _ in 0..<2 { try await a.sync() }
            XCTAssertEqual(subject.sends, [2, 0], "\(how)")
            status = try await a.status
            XCTAssertEqual(status.repairCount, 0, "\(how)")
            try await assertSame(subject.macs, Self.shown)
        }
    }

    /// One of each: an item that is rolled back, one that is under an older wrap, one that is missing, a statement that is
    /// missing, and a token that has expired. `whole` are the records before that, without the heads.
    private func damaged() async throws -> (macs: [Mac], whole: [SyncFetchedRecord]) {
        let macs = try await library("A", "B"), a = macs[0]
        for name in ["BACK", "GONE", "WRAP"] { try a.create("SYNTHETIC-\(name)") }
        try await assertSame(macs)
        let back = try record(try name(a, "SYNTHETIC-BACK"))
        try a.change("SYNTHETIC-BACK", to: "synthetic-second")
        try await assertSame(macs)
        let id = try a.item("SYNTHETIC-WRAP"), wrapped = try record(.item(id)), there = try await onServer(id, for: a)
        try await a.rotate()
        for mac in macs { try await mac.coordinator.refresh() }
        insert(try await a.sealed(try XCTUnwrap(there), epoch: 2))
        try await assertSame(macs)
        let whole = server.records(in: Mac.libraryID).filter { !$0.name.hasPrefix("h_") }
        insert(back)
        insert(wrapped)
        let statement = try await a.pass.chain.path[1].recordName
        for name in [try name(a, "SYNTHETIC-GONE"), statement] { server.deleteRecord(named: name.text, in: Mac.libraryID) }
        server.expireChangeTokens(in: Mac.libraryID)
        return (macs, whole)
    }

    private func digests(_ mac: Mac) async throws -> [SyncDigest?] {
        var digests = [SyncDigest?]()
        for name in ["BACK", "GONE", "WRAP"] {
            digests.append(try await onServer(try mac.item("SYNTHETIC-\(name)"), for: mac)?.digest)
        }
        return digests
    }

    /// A stops after each commit of its cycle in turn, or its gate closes there. What it had handed over goes again after the
    /// hour at the latest, and everything is whole again.
    private func endAfterCommits(closingTheGate: Bool) async throws {
        let shown = ["SYNTHETIC-BACK = synthetic-second, ask", "SYNTHETIC-GONE = synthetic-value, ask", "SYNTHETIC-WRAP = synthetic-value, ask"]
        let undisturbed = try await damaged(), counting = SyncCommitObserver()
        try undisturbed.macs[0].observe(counting)
        try await undisturbed.macs[0].sync()
        try undisturbed.macs[0].stopObserving(counting)
        XCTAssertGreaterThan(counting.count, 10)
        for last in 0..<counting.count {
            try await startOver()
            let (macs, whole) = try await damaged(), a = macs[0], access = a.vault.deviceAccess
            let what = "\(closingTheGate ? "closed" : "stopped") after \(last) commits"
            let observer = closingTheGate ? SyncCommitObserver { if $0 == last { access.invalidateAccount() } } : .init(allowing: last)
            try a.observe(observer)
            do { try await a.sync() } catch {}
            try a.stopObserving(observer)
            if closingTheGate { a.openGate() } else { try await a.relaunch() }
            try await a.sync()
            // A relaunch gives up what the end of the token had shown, so another one ends.
            server.expireChangeTokens(in: Mac.libraryID)
            a.clock.advance(by: 3_600)
            for _ in 0..<2 { try await a.sync() }

            let there = server.records(in: Mac.libraryID).filter { !$0.name.hasPrefix("h_") }
            XCTAssertEqual(there.map(\.name), whole.map(\.name), what)
            XCTAssertEqual(there.map(\.envelopes), whole.map(\.envelopes), what)
            XCTAssertEqual(there.filter { $0.name.hasPrefix("i_") }.map(\.epoch), [2, 2, 2], what)
            let status = try await a.status
            XCTAssertEqual([status.repairCount, status.repeatedRepairCount], [0, 0], what)
            let before = try await digests(a)
            try await assertSame(macs, shown, what)
            let after = try await digests(a)
            XCTAssertEqual(before, after, what)
        }
    }

    func testAStopAfterAnyCommitOfARepair() async throws { try await endAfterCommits(closingTheGate: false) }
    func testAGateThatClosesAfterAnyCommitOfARepair() async throws { try await endAfterCommits(closingTheGate: true) }
}
