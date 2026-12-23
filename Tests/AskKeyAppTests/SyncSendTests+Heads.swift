import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// This Mac's own head (credential-sync spec → Heads; Sending → Unconfirmed versions).
extension SyncSendTests {
    private func headOnServer(_ mac: Mac) async throws -> SyncHead? {
        let name = SyncRecordName.head(mac.member.headID)
        guard let record = server.records(in: Mac.libraryID).first(where: { $0.name == name.text }) else { return nil }
        let epoch = UInt32(record.epoch), keys = try await mac.pass.keyring.epochKeys, key = try XCTUnwrap(keys[epoch])
        let opened = try SyncHead.open(record: try XCTUnwrap(record.body), name: name, libraryID: Mac.libraryID, formatVersion: 1, epoch: record.epoch,
                                       contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Mac.libraryID, epoch: epoch))
        guard case .current(let head) = opened else { return nil }
        return head
    }

    private func isOnlyHead(_ batch: SyncOutboundBatch) -> Bool { batch.saves.count == 1 && batch.saves[0].name.recordType == .head }

    /// At most one a minute, and only when it says something new: what was sent, what was applied, and the chain's tip.
    func testAHeadGoesOnceAMinuteWhenItSaysSomethingNew() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged()
        let one = try a.create("SYNTHETIC-ONE")
        try await a.send()
        XCTAssertEqual(log.headCount, 0)
        var next = await a.coordinator.nextSend
        XCTAssertEqual(next, a.clock.now() + 60)
        a.clock.advance(by: 59)
        try await a.send()
        XCTAssertEqual(log.headCount, 0)
        a.clock.advance(by: 1)
        try await a.send()
        XCTAssertEqual(log.headCount, 1)
        var head = try await headOnServer(a)
        XCTAssertEqual(head?.versions.map(\.itemID), [one])
        next = await a.coordinator.nextSend
        XCTAssertNil(next)

        // Nothing is new, whatever time passes and whatever is fetched.
        for _ in 0..<3 {
            a.clock.advance(by: 300)
            try await a.sync()
        }
        XCTAssertEqual(log.headCount, 1)
        // What another Mac sent and this one applied is new to it, and so is another statement.
        let two = try b.create("SYNTHETIC-TWO")
        try await b.sync()
        try await a.sync()
        XCTAssertEqual(log.headCount, 2)
        head = try await headOnServer(a)
        XCTAssertEqual(head.map { Set($0.versions.map(\.itemID)) }, [one, two])
        a.clock.advance(by: 60)
        let statement = try await a.rotate()
        try await a.send()
        XCTAssertEqual(log.headCount, 3)
        head = try await headOnServer(a)
        XCTAssertEqual(head?.chainDigest, statement.digest)
        XCTAssertEqual(head?.epoch, 2)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.keptHead(a.admission), head)
        // A statement of another Mac's is new too, without a new epoch.
        let c = try mac("C")
        _ = try await b.add(c)
        a.clock.advance(by: 60)
        try await a.sync()
        XCTAssertEqual(log.headCount, 4)
        // It is stored, so a relaunch sends none either.
        try await a.relaunch()
        a.clock.advance(by: 300)
        try await a.sync()
        XCTAssertEqual(log.headCount, 4)
    }

    /// A body in an asset may take long, so a head that is due goes before it, and after every other version.
    func testAHeadGoesBeforeABodyInAnAsset() async throws {
        let a = try await library("A", "B")[0], log = try await a.logged()
        a.clock.advance(by: 60)
        let large = try a.create("SYNTHETIC-LARGE", large()), small = try a.create("SYNTHETIC-SMALL")
        try await a.send()
        XCTAssertEqual(log.batches.map { $0.saves.map(\.name) }, [[.item(small)], [.head(a.member.headID)], [.item(large)]])
    }

    /// An Add names a counter that this Mac's head must reach before the new one can sync, so the head goes at once,
    /// before everything else, and within a minute of the last one.
    func testAHeadThatAnAddWaitsForGoesFirst() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(isFresh: true), c = try mac("C")
        try a.create("SYNTHETIC-ONE")
        try await a.send()
        // The Add of B in `library` waited for one, too.
        XCTAssertEqual(log.batches.map(isOnlyHead), [true, false])
        log.clear()
        try a.create("SYNTHETIC-TWO")
        try a.set("SYNTHETIC-ONE", .hidden)
        let counter = 1 + (try await headOnServer(a)?.counter ?? 0)
        let consent = try await a.consent(toAdd: c)
        _ = try await a.coordinator.append(approvedBy: consent) { [member = c.member] pass in
            SyncChainDraft(body: .add(member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: Mac.transcript("C")),
                                      enrollerHeadCounter: counter),
                           epochKeys: pass.keyring.epochKeys, transcript: Mac.transcript("C"))
        }
        log.clear()
        try await a.send()
        XCTAssertEqual(log.batches.map(isOnlyHead), [true, false])
        let head = try await headOnServer(a)
        XCTAssertGreaterThanOrEqual(head?.counter ?? 0, counter)
    }

    /// The counter that an Add names is a floor for this Mac's own, wherever that one has been: one head reaches it.
    func testAnAddWithAHighCounterTakesOneHead() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), c = try mac("C"), consent = try await a.consent(toAdd: c)
        _ = try await a.coordinator.append(approvedBy: consent) { [member = c.member] pass in
            SyncChainDraft(body: .add(member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: Mac.transcript("C")),
                                      enrollerHeadCounter: 5_000),
                           epochKeys: pass.keyring.epochKeys, transcript: Mac.transcript("C"))
        }
        log.clear()
        try await a.send()
        XCTAssertEqual(log.headCount, 1)
        let head = try await headOnServer(a)
        XCTAssertGreaterThanOrEqual(head?.counter ?? 0, 5_000)
    }

    /// CloudKit saved a head whose answer was lost. The fetched copy confirms it, and no other goes.
    func testTheFetchedCopyConfirmsAHead() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        try a.create("SYNTHETIC-ONE")
        try await a.send()
        a.clock.advance(by: 60)
        log.clear()
        a.transport.failNext(.send, with: .timedOut, after: 1)
        try await a.send()
        XCTAssertEqual(log.headCount, 1)
        let sent = try await headOnServer(a)
        XCTAssertNotEqual(try a.keptHead(a.admission), sent)
        a.clock.advance(by: 300)
        try await a.sync()
        XCTAssertEqual(log.headCount, 1)
        XCTAssertEqual(try a.keptHead(a.admission), sent)
        XCTAssertEqual(try a.setAside, [])
    }

    /// A head that was lost on the way is never offered again. Its fetched copy confirms it; without one, a fresh head
    /// goes after the next scheduled fetch, with a counter of its own.
    func testAHeadWithoutAnAnswerIsReplacedByAFreshOne() async throws {
        for error in [SyncTransportError.timedOut, .cancelled, .other, .networkUnavailable, .tooLarge] {
            for isSaved in [false, true] where !isSaved || error != .tooLarge {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), what = "\(error), saved: \(isSaved)"
                try a.create("SYNTHETIC-ONE")
                try await a.send()
                a.clock.advance(by: 60)
                log.clear()
                a.transport.failNext(.send, with: error, after: isSaved ? 1 : 0)
                try await a.send()
                XCTAssertEqual(log.headCount, 1, what)
                let first = try XCTUnwrap(log.batches.last?.saves.first)
                a.clock.advance(by: 120)
                // It holds no item up.
                try a.create("SYNTHETIC-TWO")
                try await a.coordinator.refresh(beforeSend: true)
                try await a.send()
                XCTAssertTrue(try a.isIdle, what)
                // Only a wait lets it go before the next scheduled fetch.
                XCTAssertEqual(log.headCount, error == .networkUnavailable ? 2 : 1, what)
                try await a.sync()
                let heads = log.batches.filter(isOnlyHead).map { $0.saves[0] }
                XCTAssertEqual(heads.count, 2, what)
                XCTAssertNotEqual(heads.last?.body, first.body, what)
                let onServer = try await headOnServer(a)
                XCTAssertEqual(try a.keptHead(a.admission), onServer, what)
                XCTAssertEqual(onServer?.versions.count, 2, what)
            }
        }
    }

    /// Another copy of this Mac's record is on the server, or none: the head goes over it, however old it is. A server
    /// that always has another one gets three for each scheduled fetch.
    func testAHeadGoesOverWhatTheServerHas() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged(), server = server
        let name = SyncRecordName.head(a.member.headID), old = try record(name)
        a.clock.advance(by: 60)
        try a.create("SYNTHETIC-ONE")
        try await a.send()
        XCTAssertEqual(log.headCount, 1)
        for isGone in [false, true] {
            log.clear()
            server.withhold(from: "A") { $0 == name.text }
            if isGone { server.deleteRecord(named: name.text, in: Mac.libraryID) } else { insert(old) }
            a.clock.advance(by: 60)
            try a.change("SYNTHETIC-ONE", to: "synthetic-\(isGone)")
            try await a.send()
            XCTAssertEqual(log.headCount, 2, "gone: \(isGone)")
            try await b.coordinator.refresh()
            let head = try await headOnServer(a)
            XCTAssertEqual(try b.keptHead(a.admission), head)
            XCTAssertEqual(head?.versions, try a.vault.syncHeadLists(libraryID: Mac.libraryID).versions)
        }
        try await a.coordinator.refresh()
        log.onSend { if $0.saves.contains(where: { $0.name == name }) { server.insert(old, in: Mac.libraryID) } }
        log.clear()
        a.clock.advance(by: 60)
        try a.change("SYNTHETIC-ONE", to: "synthetic-last")
        try await a.send()
        XCTAssertEqual(log.headCount, 3)
        XCTAssertTrue(try a.isIdle)
        a.clock.advance(by: 120)
        try await a.coordinator.refresh(beforeSend: true)
        try await a.send()
        XCTAssertEqual(log.headCount, 3)
        log.onSend(nil)
        try await a.sync()
        XCTAssertEqual(log.headCount, 4)
    }

    /// A record under this Mac's head name that does not open is set aside like any other, and nothing is saved over it
    /// until the person ignores it. The items go all the same.
    func testAHeadThatWasSetAsideIsNotReplaced() async throws {
        let macs = try await library("A", "B"), a = macs[0], name = SyncRecordName.head(a.member.headID)
        let log = try await a.logged()
        var strange = try record(name)
        strange.body = Data(count: 64)
        insert(strange)
        let stands = try record(name)
        try await a.sync()
        XCTAssertEqual(try a.setAside, [name.text])
        a.clock.advance(by: 60)
        try a.create("SYNTHETIC-ONE")
        for _ in 0..<2 { try await a.sync() }
        XCTAssertTrue(try a.isIdle)
        XCTAssertEqual(try record(name), stands)
        XCTAssertEqual(log.headCount, 0)
        XCTAssertEqual(try a.vault.ignoreSyncSetAsideRecords(using: .allow), [name.text])
        try await a.send()
        XCTAssertEqual(log.headCount, 1)
        XCTAssertEqual(try a.setAside, [])
        let head = try await headOnServer(a)
        XCTAssertEqual(head?.versions.count, 1)
    }

    /// A head that cannot be made holds up no item, and is tried again after the next scheduled fetch.
    func testAHeadThatCannotBeMadeHoldsNothingUp() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        try a.create("SYNTHETIC-LARGE", large())
        a.transport.failNext(.send, with: .timedOut)
        try await a.send()
        XCTAssertEqual(try a.vault.syncBuiltVersions().count, 1)
        try await a.coordinator.refresh()
        a.clock.advance(by: 60)
        a.identity.refusesMessageKey = true
        log.clear()
        try await a.send()
        XCTAssertTrue(try a.isIdle)
        XCTAssertEqual(log.headCount, 0)
        a.identity.refusesMessageKey = false
        try await a.sync()
        XCTAssertEqual(log.headCount, 1)
        try await assertSame(macs)
    }
}
