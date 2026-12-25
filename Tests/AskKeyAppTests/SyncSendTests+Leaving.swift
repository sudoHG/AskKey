import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

private extension SyncCoordinator {
    /// What a Leave does, in one operation.
    func leave(approvedBy grant: SyncSignatureGrant) async throws -> SyncHead {
        try await serialized { (turn: borrowing Turn) in
            let head = try await self.saveHead(turn), named = SyncStatement.FinalHead(counter: head.counter, digest: head.digest)
            try await self.append(turn, approvedBy: grant) { _ in SyncChainDraft(body: .leave(.leaveSync, finalHead: named)) }
            return head
        }
    }
}

/// The head that a statement is to name (credential-sync spec → Heads; Removal, leaving, erase and reset).
extension SyncSendTests {
    /// CloudKit has the very head that is returned, whatever its save met: no answer, another copy of this Mac's record, or
    /// none. It is the same one however often it goes, and it does not wait a minute after the last. The next one does.
    func testTheHeadForAStatementIsTheOneThatCloudKitHas() async throws {
        let lost: [String: SyncTransportError] = ["timed out": .timedOut, "cancelled": .cancelled, "failed": .other]
        for what in ["answered", "another", "gone"] + lost.keys.sorted() {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), name = SyncRecordName.head(a.member.headID)
            let item = try a.create("SYNTHETIC-ONE")
            try await a.send()
            XCTAssertEqual(log.headCount, 0)
            if let error = lost[what] { a.transport.failNext(.send, with: error, after: 1) }
            if what == "another" { insert(try record(name)) }
            if what == "gone" { server.deleteRecord(named: name.text, in: Mac.libraryID) }

            let head = try await a.coordinator.saveHead()
            let there = try await headOnServer(a), sent = log.batches.filter(isOnlyHead).map { $0.saves[0].body }
            XCTAssertEqual(there, head, what)
            XCTAssertEqual(try a.keptHead(a.admission), head, what)
            XCTAssertEqual(head.versions.map(\.itemID), [item], what)
            XCTAssertEqual(sent.count, ["another", "gone"].contains(what) ? 2 : 1, what)
            XCTAssertEqual(Set(sent).count, 1, what)

            log.clear()
            try a.create("SYNTHETIC-TWO")
            try await a.send()
            let next = await a.coordinator.nextSend
            XCTAssertEqual(next, a.clock.now() + 60, what)
            XCTAssertEqual(log.headCount, 0, what)
            a.clock.advance(by: 60)
            try await a.send()
            XCTAssertEqual(log.headCount, 1, what)
            try await assertSame(macs)
        }
    }

    /// A head that CloudKit does not have is not sent again, and the caller learns why. The next call makes a fresh one. What
    /// was lost holds back neither that one nor, once it is saved, this Mac's next.
    func testAHeadThatNoStatementCanName() async throws {
        let errors: [(SyncTransportError, wait: TimeInterval)] = [
            (.timedOut, 0), (.cancelled, 0), (.other, 0), (.tooLarge, 0), (.quotaExceeded, 0), (.rateLimited(retryAfter: 120), 120),
            (.networkUnavailable, 30)
        ]
        for (error, wait) in errors {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), coordinator = a.coordinator!
            let before = try a.keptHead(a.admission)
            try a.create("SYNTHETIC-ONE")
            try await a.send()
            a.transport.failNext(.send, with: error)
            await assertThrows(error) { try await coordinator.saveHead() }
            XCTAssertEqual(log.headCount, 1, "\(error)")
            XCTAssertEqual(try a.keptHead(a.admission), before, "\(error)")
            if wait > 0 {
                await assertThrows(error) { try await coordinator.saveHead() }
                XCTAssertEqual(log.headCount, 1, "\(error)")
                a.clock.advance(by: wait)
            }
            let lost = try XCTUnwrap(log.batches.last?.saves.first), first = try await self.head(of: a, lost.body, under: lost.epoch)
            let head = try await coordinator.saveHead(), there = try await headOnServer(a)
            XCTAssertEqual(there, head, "\(error)")
            XCTAssertGreaterThan(head.counter, try XCTUnwrap(first).counter, "\(error)")
            try a.create("SYNTHETIC-TWO")
            a.clock.advance(by: 60)
            log.clear()
            try await a.send()
            XCTAssertEqual(log.headCount, 1, "\(error)")
            try await assertSame(macs)
        }
    }

    /// CloudKit has the head, and neither the answer nor the read by name gets through. The next one goes over it.
    func testAHeadThatNobodyCouldLookFor() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), coordinator = a.coordinator!
        a.transport.failNext(.send, with: .timedOut, after: 1)
        a.transport.failNext(.fetchRecords, with: .other)
        await assertThrows(SyncTransportError.other) { try await coordinator.saveHead() }
        let first = try await headOnServer(a), head = try await coordinator.saveHead(), there = try await headOnServer(a)
        XCTAssertEqual(there, head)
        XCTAssertNotEqual(first, head)
        XCTAssertEqual(log.headCount, 2)
        try await assertSame(macs)
    }

    /// Where this Mac may send no head, none goes: while it is frozen, while another Mac's Leave waits for its Rotate, and
    /// over a record that it could not read. A server that always has another copy gets three, and one that shows a new epoch
    /// or a later head of this Mac's meanwhile gets no other, which the others would not read, or ignore.
    func testAHeadThatMayNotBeSaved() async throws {
        for (what, count) in [("frozen", 0), ("leave", 0), ("set aside", 0), ("always another", 3), ("epoch", 1), ("later", 1)] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], name = SyncRecordName.head(a.member.headID)
            let log = try await a.logged(), old = try record(name), server = server
            switch what {
            case "frozen": insert(try await b.head(1_000, at: 9, digest: Mac.digest("other")))
            case "leave": try await macs[2].leave()
            case "set aside":
                var strange = old
                strange.body = Data(count: 64)
                insert(strange)
            case "always another": log.onSend { _ in server.insert(old, in: Mac.libraryID) }
            case "later":
                let later = try await a.head(5_000)
                log.onSend { _ in server.insert(later, in: Mac.libraryID) }
            default:
                server.withhold(from: "A") { $0.hasPrefix("s_") || $0 == SyncRecordName.tip.text }
                try await b.rotate()
                log.onSend { _ in
                    server.release(to: "A")
                    server.insert(old, in: Mac.libraryID)
                }
            }
            await assertThrows(SyncCoordinatorError.headNotSaved) { try await a.coordinator.saveHead() }
            XCTAssertEqual(log.headCount, count, what)
            log.onSend(nil)
            guard count > 0 else { continue }
            let head = try await a.coordinator.saveHead(), there = try await headOnServer(a)
            XCTAssertEqual(there, head, what)
            XCTAssertEqual(head.epoch, what == "epoch" ? 2 : 1, what)
            XCTAssertGreaterThan(head.counter, what == "later" ? 5_000 : 0)
        }
    }

    /// The App stops after any commit of the save. Whether or not CloudKit has that head, the next one can be named.
    func testAStopWhileAHeadIsSaved() async throws {
        var last = 0, isDone = false
        while !isDone {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], observer = SyncCommitObserver(allowing: last)
            _ = try await a.logged()
            try a.create("SYNTHETIC-ONE")
            try await a.send()
            try a.observe(observer)
            isDone = (try? await a.coordinator.saveHead()) != nil
            try a.stopObserving(observer)
            try await a.relaunch()
            let head = try await a.coordinator.saveHead(), there = try await headOnServer(a)
            XCTAssertEqual(there, head, "after \(last) commits")
            try await assertSame(macs)
            last += 1
        }
        XCTAssertGreaterThan(last, 3)
    }

    /// A Leave names the head that this Mac saved for it in the same operation, so its versions count for the others. They
    /// have all of them then, and the Rotate waits for nothing.
    func testALeaveNamesTheHeadThatWasSaved() async throws {
        for isLost in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try c.admission
            try c.create("SYNTHETIC-ONE")
            try await c.sync()
            let grant = try await c.grant(.leave(.leaveSync)), coordinator = c.coordinator!
            if isLost { c.transport.failNext(.send, with: .timedOut, after: 1) }
            let head = try await coordinator.leave(approvedBy: grant)
            try await a.coordinator.refresh()
            let chain = try await a.pass.chain
            XCTAssertEqual(chain.tip.kind, .rotate)
            XCTAssertTrue(SyncEligibility(state: chain.state).isFinalHead(head))
            XCTAssertEqual(try a.keptHead(admission), head)
            XCTAssertEqual(try a.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
            try await assertSame([a, b], ["SYNTHETIC-ONE = synthetic-value, ask"])
            for mac in [a, b] { XCTAssertEqual(try mac.vault.syncHolds(), [], mac.name) }
        }
    }

    /// CloudKit may have a head whose answer never came under an epoch that nothing else here names. That is remembered
    /// before the head goes, over a relaunch too, until CloudKit is known to have this one or a later one.
    func testTheEpochsOfHeadsWithoutAnAnswer() async throws {
        let a = try await library("A", "B")[0], name = SyncRecordName.head(a.member.headID)
        func epochs() throws -> [UInt32] { try a.vault.syncOwnHead(of: a.admission, named: name).sentEpochs }
        func lose(saved: Bool) async throws {
            a.transport.failNext(.send, with: .timedOut, after: saved ? 1 : 0)
            a.transport.failNext(.fetchRecords, with: .other)
            await assertThrows(SyncTransportError.other) { try await a.coordinator.saveHead() }
        }
        _ = try await a.logged()
        XCTAssertEqual(try epochs(), [])
        for _ in 0..<2 { try await lose(saved: false) }
        XCTAssertEqual(try epochs(), [1])
        // One that nothing waits for counts as well.
        try await a.rotate()
        a.clock.advance(by: 60)
        a.transport.failNext(.send, with: .timedOut)
        try await a.sync()
        XCTAssertEqual(try epochs(), [1, 2])
        try await a.relaunch()
        // The one before the last says nothing of that one.
        try await a.coordinator.refresh()
        server.withhold(from: "A") { $0 == name.text }
        try await lose(saved: true)
        try await lose(saved: false)
        let first = try await headOnServer(a)
        server.release(to: "A")
        try await a.coordinator.refresh()
        XCTAssertEqual(try a.keptHead(a.admission), first)
        XCTAssertEqual(try epochs(), [1, 2])
        _ = try await a.coordinator.saveHead()
        XCTAssertEqual(try epochs(), [], "answered")
        try await lose(saved: true)
        XCTAssertEqual(try epochs(), [2])
        try await a.coordinator.refresh()
        XCTAssertEqual(try epochs(), [], "fetched")
    }
}
