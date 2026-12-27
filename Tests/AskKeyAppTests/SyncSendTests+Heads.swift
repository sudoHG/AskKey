import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// This Mac's own head (credential-sync spec → Heads; Sending → Unconfirmed versions).
extension SyncSendTests {
    func headOnServer(_ mac: Mac) async throws -> SyncHead? {
        let name = SyncRecordName.head(mac.member.headID)
        guard let record = server.records(in: Mac.libraryID).first(where: { $0.name == name.text }) else { return nil }
        return try await head(of: mac, try XCTUnwrap(record.body), under: UInt32(record.epoch))
    }

    func head(of mac: Mac, _ body: Data, under epoch: UInt32) async throws -> SyncHead? {
        let keys = try await mac.pass.keyring.epochKeys, key = try XCTUnwrap(keys[epoch])
        let opened = try SyncHead.open(record: body, name: .head(mac.member.headID), libraryID: Mac.libraryID, formatVersion: 1, epoch: Int64(epoch),
                                       contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Mac.libraryID, epoch: epoch))
        guard case .current(let head) = opened else { return nil }
        return head
    }

    func isOnlyHead(_ batch: SyncOutboundBatch) -> Bool { batch.saves.count == 1 && batch.saves[0].name.recordType == .head }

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

    /// The new Mac takes the library to be what the head lists that its Add names. So that one goes once CloudKit has all that
    /// the Mac that adds it can still send, whether that one founded the library or not, and then within a minute of the last.
    func testAHeadThatAnAddNamesListsEverything() async throws {
        let macs = try await library("A", "B")
        var items: Set<SyncID> = []
        for (mac, other) in zip(macs, ["C", "D"]) {
            let log = try await mac.logged()
            let small = try mac.create("SYNTHETIC-\(other)"), big = try mac.create("SYNTHETIC-LARGE \(other)", large())
            items.formUnion([small, big])
            let counter = try await addNamingTheNextHead(mac, self.mac(other))
            log.clear()
            try await mac.send()
            XCTAssertEqual(log.batches.map { $0.saves.map(\.name) }, [[.item(small)], [.item(big)], [.head(mac.member.headID)]], mac.name)
            let head = try await headOnServer(mac)
            XCTAssertGreaterThanOrEqual(head?.counter ?? 0, counter, mac.name)
            XCTAssertEqual(head.map { Set($0.versions.map(\.itemID)) }, items, mac.name)
        }
    }

    /// CloudKit may have a version whose send had no answer, or not. The head waits until a scheduled fetch has brought that one
    /// or let it go again, and no other head goes before that.
    func testAHeadThatAnAddNamesWaitsForAnAnswer() async throws {
        for error in [SyncTransportError.timedOut, .cancelled, .other] {
            for isSaved in [false, true] {
                try await startOver()
                let a = try await library("A", "B")[0], log = try await a.logged(), what = "\(error), saved: \(isSaved)"
                let one = try a.create("SYNTHETIC-ONE")
                try await addNamingTheNextHead(a, mac("C"))
                log.clear()
                a.transport.failNext(.send, with: error, after: isSaved ? 1 : 0)
                try await a.send()
                a.clock.advance(by: 120)
                try await a.send()
                XCTAssertEqual(log.items, [[.item(one)]], what)
                XCTAssertEqual(log.headCount, 0, what)
                try await a.sync()
                XCTAssertEqual(log.items.count, isSaved ? 1 : 2, what)
                XCTAssertEqual(log.headCount, 1, what)
                let head = try await headOnServer(a)
                XCTAssertEqual(head?.versions.map(\.itemID), [one], what)
            }
        }
    }

    /// An upload that has reached its deadline may do so each time. The head goes without it, and before its next try, also
    /// where that is a restriction.
    func testAHeadThatAnAddNamesGoesWithoutALateUpload() async throws {
        let a = try await library("A", "B")[0], log = try await a.logged(), transport = a.transport!
        let small = try a.create("SYNTHETIC-SMALL"), big = try a.create("SYNTHETIC-LARGE", large())
        log.onSend { if $0.saves.contains(where: { $0.name == .item(big) }) { transport.failNext(.send, with: .timedOut) } }
        let own = SyncRecordName.head(a.member.headID)
        let rounds: [(String, [[SyncRecordName]])] = [
            ("C", [[.item(small)], [.item(big)], [own]]), ("D", [[.item(big)], [own]]), ("E", [[own], [.item(big)]]),
        ]
        for (name, sent) in rounds {
            // A new version, so it gets a try of its own.
            if name == "D" { try a.set("SYNTHETIC-LARGE", .hidden) }
            try await addNamingTheNextHead(a, mac(name))
            log.clear()
            try await a.send()
            XCTAssertEqual(log.batches.map { $0.saves.map(\.name) }, sent, name)
            let head = try await headOnServer(a)
            XCTAssertEqual(head?.versions.map(\.itemID), [small], name)
            a.clock.advance(by: 3_600)
        }
    }

    /// While the storage is full no head goes, however often a fetch lets something be tried again.
    func testAFullStorageHoldsBackAHeadThatAnAddNames() async throws {
        let a = try await library("A", "B")[0], log = try await a.logged(), transport = a.transport!
        try a.create("SYNTHETIC-ONE")
        try await addNamingTheNextHead(a, mac("C"))
        log.clear()
        log.onSend { _ in transport.failNext(.send, with: .quotaExceeded) }
        for _ in 0..<2 {
            try await a.sync()
            a.clock.advance(by: 300)
        }
        XCTAssertEqual(log.batches.map(isOnlyHead), [false, false])
        log.onSend(nil)
        try await a.sync()
        XCTAssertEqual(log.batches.map(isOnlyHead), [false, false, false, true])
    }

    /// With nothing else to send, only a head shows that there is room again. One goes after each scheduled fetch, and none once
    /// it was saved.
    func testAHeadFindsOutThatTheStorageHasRoomAgain() async throws {
        let a = try await library("A", "B")[0], log = try await a.logged(), transport = a.transport!
        for _ in 0..<2 {
            try await a.sync()
            a.clock.advance(by: 300)
        }
        log.onSend { _ in transport.failNext(.send, with: .quotaExceeded) }
        await assertThrows(SyncTransportError.quotaExceeded) { _ = try await a.coordinator.saveHead() }
        log.clear()
        for (heads, isFull) in [(1, true), (2, true), (3, false), (3, false)] {
            if !isFull { log.onSend(nil) }
            a.clock.advance(by: 300)
            try await a.sync()
            XCTAssertEqual(log.batches.map(isOnlyHead), .init(repeating: true, count: heads))
            let isOverQuota = try await a.coordinator.status.isOverQuota
            XCTAssertEqual(isOverQuota, isFull, "\(heads)")
        }
    }

    /// Adds C, naming the counter that this Mac's next head has at least, and returns it.
    @discardableResult
    private func addNamingTheNextHead(_ a: Mac, _ c: Mac) async throws -> UInt64 {
        let counter = 1 + (try a.keptHead(a.admission)?.counter ?? 0), consent = try await a.consent(toAdd: c), name = c.name
        _ = try await a.coordinator.append(approvedBy: consent) { [member = c.member] pass in
            SyncChainDraft(body: .add(member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: Mac.transcript(name)),
                                      enrollerHeadCounter: counter),
                           epochKeys: pass.keyring.epochKeys, transcript: Mac.transcript(name))
        }
        return counter
    }

    /// An earlier head that was lost holds up neither the one that a new Add waits for nor, once that one is lost too, the
    /// one that the next Add does. For the same Add, the next head goes a minute later, without a scheduled fetch and
    /// without holding an item up, and still after all of them. That holds for one that cannot be made as well.
    func testALostHeadDoesNotHoldUpTheOneThatAnAddNames() async throws {
        for error in [SyncTransportError.timedOut, .cancelled, .other, .tooLarge, nil] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), what = "\(String(describing: error))"
            func loseTheNext() { if let error { a.transport.failNext(.send, with: error) } else { a.identity.refusesMessageKey = true } }
            func tries() -> Int { error == nil ? 0 : log.headCount }
            try a.create("SYNTHETIC-ONE")
            try await a.send()
            a.clock.advance(by: 60)
            loseTheNext()
            try await a.send()
            XCTAssertEqual(tries(), error == nil ? 0 : 1, what)

            for (index, name) in ["C", "D"].enumerated() {
                a.identity.refusesMessageKey = false
                try await addNamingTheNextHead(a, mac(name))
                log.clear()
                loseTheNext()
                let turns = try await a.send()
                XCTAssertEqual(tries(), error == nil ? 0 : 1, "\(what): at once, for Add \(index + 1), and once")
                XCTAssertLessThan(turns, 4, what)
                let next = await a.coordinator.nextSend
                XCTAssertEqual(next, a.clock.now() + 60, what)
            }
            a.identity.refusesMessageKey = false
            try a.create("SYNTHETIC-TWO")
            a.clock.advance(by: 59)
            log.clear()
            try await a.send()
            XCTAssertEqual(log.batches.map(isOnlyHead), [false], what)
            a.clock.advance(by: 1)
            try a.create("SYNTHETIC-THREE")
            log.clear()
            try await a.send()
            XCTAssertEqual(log.batches.map(isOnlyHead), [false, true], what)
            let head = try await headOnServer(a)
            XCTAssertEqual(try a.keptHead(a.admission), head, what)
            XCTAssertEqual(head?.versions.count, 3, what)
        }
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
                var counters: [UInt64] = []
                for sent in heads { counters += [try await head(of: a, sent.body, under: sent.epoch)?.counter].compactMap { $0 } }
                XCTAssertEqual(counters.count, 2, what)
                XCTAssertLessThan(counters[0], counters[1], what)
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
        // What the last one met is not known any more after a scheduled fetch, so one more meets it.
        try await a.sync()
        XCTAssertEqual(log.headCount, 5)
        let head = try await headOnServer(a)
        XCTAssertEqual(try a.keptHead(a.admission), head)
    }

    /// What a save met on the server is what the next one replaces, until a scheduled fetch has brought what is there now.
    func testAFetchedHeadIsReplacedAsItIs() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), name = SyncRecordName.head(a.member.headID)
        let old = try record(name), transport = a.transport!
        try a.create("SYNTHETIC-ONE")
        try await a.send()
        a.clock.advance(by: 60)
        insert(old)
        // The second one, over what the first one met, is saved without an answer.
        log.onSend { [log] _ in if log.headCount == 2 { transport.failNext(.send, with: .timedOut, after: 1) } }
        try await a.send()
        XCTAssertEqual(log.headCount, 2)
        log.onSend(nil)
        try await a.sync()
        let head = try await headOnServer(a)
        XCTAssertEqual(try a.keptHead(a.admission), head)
        try a.change("SYNTHETIC-ONE", to: "synthetic-second")
        a.clock.advance(by: 60)
        log.clear()
        try await a.send()
        XCTAssertEqual(log.headCount, 1)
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
        XCTAssertEqual(try a.vault.ignoreSyncSetAsideRecords(using: .accepted), [name.text])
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
        a.transport.failNext(.send, with: .other)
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
        a.clock.advance(by: 60)
        try await a.sync()
        XCTAssertEqual(log.headCount, 1)
        try await assertSame(macs)
    }
}
