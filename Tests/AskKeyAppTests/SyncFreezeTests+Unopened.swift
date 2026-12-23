import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A head that this Mac cannot open says that the server has more than it gives. Only what opens ends that.
extension SyncFreezeTests {
    /// The epochs of the staged heads that a pass could still open.
    func stagedHeadEpochs(_ mac: Mac) throws -> [Int64] {
        let binding = try XCTUnwrap(mac.vault.syncBinding()?.id)
        return try mac.vault.syncStagedRows(binding: binding).filter { $0.name.hasPrefix("h_") }.compactMap {
            guard let record = try mac.vault.syncStagedRecord($0, binding: binding).record, record.formatVersion == 1, record.body != nil
            else { return nil }
            return record.epoch
        }
    }

    /// A lost Mac is still signed in. The server hides from B that A removed it, and it rotates to the epoch that A's head
    /// names. B then has an epoch of that number, but A's head still does not open.
    func testTheSameEpochFromAnotherMacEndsNothing() async throws {
        let macs = try await library("A", "B", "E"), a = macs[0], b = macs[1], e = macs[2]
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE", permission: .allowed))
        try await b.coordinator.refresh()
        for name in ["B", "E"] { server.withhold(from: name) { $0.hasPrefix("s_") || $0 == SyncRecordName.tip.text } }
        let removal = try await a.remove(e.admission)
        insert(try await a.head())
        try await b.coordinator.refresh()
        try await assertFreeze(.unopened, on: b)

        server.ignoresChangeTags = true
        let rotation = try await e.rotate()
        server.ignoresChangeTags = false
        server.withhold(from: "B") { $0 == removal.recordName.text }
        try stage([try record(rotation.recordName)], on: b)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            let pass = try await b.pass
            XCTAssertEqual(pass.chain.tip, rotation)
            XCTAssertEqual(Set(pass.keyring.epochKeys.keys), [1, 2])
            XCTAssertEqual(pass.evidence, [try a.admission: .unopened])
            try await assertFreeze(.unopened, on: b)
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
            try await b.relaunch()
        }
        // The Remove arrives, and the person decides between the two.
        server.release(to: "B")
        try stage([try record(removal.recordName)], on: b)
        try await b.coordinator.refresh()
        try await assertFreeze(.fork, on: b)
        try await choose(removal, on: b)
        try await assertFreeze(nil, on: b)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
    }

    /// The server leaves out the envelopes of a Rotate. The chain has reached the epoch, yet this Mac cannot read what is
    /// written under it, in whichever order the two arrive. The whole record ends it, with no other head.
    func testAnEpochWithoutItsKeyIsBeyondThisMacToo() async throws {
        for headComesFirst in [false, true] {
            try await startOver()
            let (a, b) = try await pair()
            server.withhold(from: "B") { $0.hasPrefix("s_") }
            let rotation = try await a.rotate(), whole = try record(rotation.recordName)
            var stripped = whole
            stripped.envelopes = nil
            insert(try await a.head())
            if headComesFirst { try await b.coordinator.refresh() }
            try stage([stripped], on: b)
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                let pass = try await b.pass
                XCTAssertEqual(pass.chain.tip, rotation)
                XCTAssertEqual(pass.missingEnvelopes, [rotation.digest])
                try await assertFreeze(.unopened, on: b)
                XCTAssertEqual(try stagedHeadEpochs(b), [2])
                try await b.relaunch()
            }
            try stage([whole], on: b)
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
            XCTAssertEqual(try b.stagedHeads, [])
        }
    }

    /// The key of an epoch can come with a later statement. What is under it opens then, so an older copy of a head says
    /// nothing.
    func testAnEpochWhoseKeyCameLaterIsNotBeyondThisMac() async throws {
        let (a, b) = try await pair()
        server.withhold(from: "B") { $0.hasPrefix("s_") }
        let first = try await a.rotate(), old = try await a.head()
        var stripped = try record(first.recordName)
        stripped.envelopes = nil
        let second = try await a.rotate()
        try stage([stripped, try record(second.recordName), try await a.head()], on: b)
        try await b.coordinator.refresh()
        try stage([old], on: b)
        try await b.coordinator.refresh()
        let pass = try await b.pass
        XCTAssertEqual(pass.missingEnvelopes, [first.digest])
        XCTAssertEqual(Set(pass.keyring.epochKeys.keys), [1, 2, 3])
        XCTAssertEqual(pass.evidence, [:])
        try await assertFreeze(nil, on: b)
    }

    /// Both sides of a fork have the next epoch. After the choice, the heads of the other side stay closed for good, which
    /// explains them.
    func testAnEpochOfBothSidesFreezesNobodyAfterTheChoice() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let (ofA, _) = try await fork(a, { try await a.rotate() }, { try await b.rotate() })
        for mac in [a, b] { insert(try await mac.head()) }
        try await c.coordinator.refresh()
        try await assertFreeze(.fork, on: c)
        let evidence = try await c.pass.evidence
        XCTAssertEqual(evidence, [try a.admission: .unopened, try b.admission: .unopened])
        try await choose(ofA, on: c)
        for _ in 0..<2 {
            try await assertFreeze(nil, on: c)
            let evidence = try await c.pass.evidence
            XCTAssertEqual(evidence, [:])
            try await c.relaunch()
            try await c.coordinator.refresh()
        }
    }

    /// A's head waits for a Rotate that is withheld. What the server sends again under A's name meanwhile, an older copy, a
    /// damaged one or one in a newer format, does not take its place, so the Rotate still ends the freeze by itself.
    func testNoOtherCopyReleasesAHeadThatWaits() async throws {
        let (a, b) = try await pair(), old = try await a.head()
        insert(old)
        try await b.coordinator.refresh()
        server.withhold(from: "B") { $0.hasPrefix("s_") }
        try await a.rotate()
        insert(try await a.head())
        try await b.coordinator.refresh()
        var damaged = old, newer = old
        damaged.body?[40] ^= 1
        newer.formatVersion = 2
        for copy in [old, damaged, newer, newer] {
            insert(copy)
            try await b.coordinator.refresh()
            try await assertFreeze(.unopened, on: b)
            XCTAssertEqual(try stagedHeadEpochs(b), [2])
            let undecided = try await b.coordinator.status.undecidedCount
            XCTAssertEqual(undecided, 1)
        }
        XCTAssertEqual(try b.stagedHeads.count, 2, "one of those that only an update reads is enough")
        server.release(to: "B")
        try await b.coordinator.refresh()
        try await assertFreeze(nil, on: b)
        XCTAssertEqual(try stagedHeadEpochs(b), [])
        XCTAssertEqual(try b.stagedHeads.count, 1)
        insert(try await a.head())
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedHeads, [], "a newer head takes its place")
    }

    /// A statement that only an update reads keeps such a head from starting a freeze, but it ends none: anybody who has the
    /// membership key could write one.
    func testANewerStatementEndsNoFreeze() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            let (a, b) = try await pair()
            insert(try await head(a))
            try await b.coordinator.refresh()
            try await assertFreeze(reason, on: b)
            var newer = try record(try await a.pass.chain.tip.recordName)
            (newer.name, newer.formatVersion) = (SyncRecordName.statement(Mac.digest("newer")).text, 2)
            insert(newer)
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                let needsNewer = try await b.pass.needsNewerVersion
                XCTAssertTrue(needsNewer)
                try await assertFreeze(reason, on: b)
                try await b.relaunch()
            }
        }
    }

    /// The head that ends a freeze came with a fetch that did not end, so what follows it may say more.
    func testAFreezeEndsOnlyAfterACompleteFetch() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            let (a, b) = try await pair()
            insert(try await head(a))
            try await b.coordinator.refresh()
            insert(try await a.head())
            for isComplete in [false, true] {
                if !isComplete { b.transport.failNext(.fetch, with: .other, after: 1) }
                do { try await b.coordinator.refresh() } catch { XCTAssertFalse(isComplete) }
                let evidence = try await b.pass.evidence
                XCTAssertEqual(evidence, [:])
                try await assertFreeze(isComplete ? nil : reason, on: b)
            }
        }
    }

    // MARK: This Mac's own statement

    /// B rotated and never heard that it got through. A has followed the Rotate and writes under its epoch.
    private func lostAnswer(reached: Bool = true) async throws -> (a: Mac, b: Mac, own: SyncStatement) {
        let (a, b) = try await pair()
        b.leavesOutOwnSaves = true
        b.transport.failNext(.send, with: .timedOut, after: reached ? 1 : 0)
        await assertThrows(SyncTransportError.timedOut) { try await b.rotate() }
        try await a.coordinator.refresh()
        insert(try await a.head())
        return (a, b, try SyncStatement(bytes: XCTUnwrap(b.stored)))
    }

    /// A fetch leaves out what this Mac saved itself, so the append is asked for by name before the freeze is judged. Until
    /// the server has answered, the read is not complete.
    func testAnOwnAppendWhoseAnswerWasLostFreezesNobody() async throws {
        let (a, b, own) = try await lostAnswer(), signed = b.identity.approvals
        b.transport.failNext(.fetchRecords, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        let isComplete = await b.coordinator.isComplete
        XCTAssertFalse(isComplete)
        XCTAssertEqual(try b.stored, own.bytes)
        try await assertFreeze(nil, on: b)
        var failure = try await b.coordinator.status.fetchFailure
        XCTAssertEqual(failure, .other)
        try await b.coordinator.refresh()
        failure = try await b.coordinator.status.fetchFailure
        XCTAssertNil(failure)
        let pass = try await b.pass, settled = await b.coordinator.settled
        XCTAssertEqual(pass.chain.tip, own)
        XCTAssertEqual(pass.evidence, [:])
        XCTAssertEqual(settled, own)
        XCTAssertNil(try b.stored)
        XCTAssertNotNil(try b.keptHead(a.admission))
        XCTAssertEqual(b.identity.approvals, signed)
        try await assertFreeze(nil, on: b)
        // Nothing is left to ask for.
        b.transport.failNext(.fetchRecords, with: .networkUnavailable)
        try await b.coordinator.refresh()
    }

    /// Nor is anything asked for when the fetch brings it.
    func testAnOwnAppendThatTheFetchBringsIsNotAskedFor() async throws {
        let (_, b, own) = try await lostAnswer()
        b.leavesOutOwnSaves = false
        b.transport.failNext(.fetchRecords, with: .networkUnavailable)
        try await b.coordinator.refresh()
        let tip = try await b.pass.chain.tip
        XCTAssertEqual(tip, own)
    }

    /// One that did not get through is not sent by that: only its flow does.
    func testAnOwnAppendThatIsNotThereStays() async throws {
        let (_, b, own) = try await lostAnswer(reached: false)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            let isApplied = await b.coordinator.isApplied, tip = try await b.pass.chain.tip
            XCTAssertTrue(isApplied)
            XCTAssertEqual(tip.digest, own.predecessor)
            XCTAssertEqual(try b.stored, own.bytes)
            XCTAssertFalse(server.records(in: Mac.libraryID).contains { $0.name == own.recordName.text })
            try await b.relaunch()
        }
    }

    /// Stopped after any commit of that read, no stop leaves the Mac frozen over its own statement.
    func testAStopWhileTheOwnAppendIsSettled() async throws {
        try await stopEverywhere({ try await self.lostAnswer().b }, atLeast: 5) { b, message in
            XCTAssertNil(try b.vault.syncBinding()?.freeze, message)
        }
    }
}
