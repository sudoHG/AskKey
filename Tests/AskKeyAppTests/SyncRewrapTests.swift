import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Rewraps after a new epoch (credential-sync spec → Sending → Rewraps). Two or three coordinators over one server, with real
/// Vaults, each on a manual clock. When an epoch goes is in `SyncRetirementTests.swift`. Synthetic values only.
final class SyncRewrapTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac
    static let one = "SYNTHETIC-ONE"

    /// Each item record on the server: its epoch, and the version in it as `mac` opens it.
    func records(for mac: Mac) async throws -> [SyncID: (epoch: Int64, digest: SyncDigest)] {
        var records = [SyncID: (epoch: Int64, digest: SyncDigest)]()
        for record in server.records(in: Mac.libraryID) {
            guard case .item(let id)? = SyncRecordName(text: record.name) else { continue }
            let there = try await onServer(id, for: mac)
            records[id] = (record.epoch, try XCTUnwrap(there).digest)
        }
        return records
    }

    /// The server has exactly these versions, all under `epoch`, and no Mac has anything left to do.
    func assertWrapped(_ digests: [SyncID: SyncDigest], under epoch: Int64, _ macs: [Mac], _ message: String = "",
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let records = try await records(for: macs[0])
        XCTAssertEqual(records.mapValues(\.digest), digests, message, file: file, line: line)
        XCTAssertEqual(Set(records.values.map(\.epoch)), [epoch], message, file: file, line: line)
        for mac in macs {
            let status = try await mac.status
            XCTAssertEqual([status.olderEpochCount, status.waitingCount, status.repairCount], [0, 0, 0], "\(mac.name) \(message)", file: file, line: line)
        }
    }

    // MARK: What is saved again

    /// The Mac that brought the epoch saves every record again, as it was signed and once: the deletions first, an upload
    /// last, and all of them after its own changes of their class, uploads too. Nobody else sends one. The Mac that brings
    /// the next epoch does the same.
    func testTheMacThatRotatedSavesEveryRecordAgain() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        for name in ["BOTH", "GONE", "KEPT"] { try a.create("SYNTHETIC-\(name)") }
        try b.create("SYNTHETIC-THEIRS")
        let upload = try b.create("SYNTHETIC-LARGE", large())
        try a.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow)
        try await assertSame(macs)
        let gone = try a.item("SYNTHETIC-GONE"), both = try a.item("SYNTHETIC-BOTH")
        try a.delete("SYNTHETIC-GONE")
        try await assertSame(macs)
        for mac in macs { try mac.change("SYNTHETIC-BOTH", to: "synthetic-\(mac.name)") }
        try await assertConflict(on: both, macs)
        let logs = [try await a.logged(), try await b.logged()], before = try await records(for: a), shown = try macs.map { try $0.shown }
        XCTAssertEqual(before.count, 7, "five credentials, a group and a branch")
        XCTAssertEqual(Set(before.values.map(\.epoch)), [1])

        try await a.rotate()
        let status = try await a.status
        XCTAssertEqual(status.olderEpochCount, 7)
        let new = try a.create("SYNTHETIC-NEW", large("y"))
        try await a.sync()
        let sent = logs[0].items.flatMap { $0 }
        XCTAssertEqual(Array(sent.prefix(2)), [.item(gone), .item(new)])
        XCTAssertEqual(sent.last, .item(upload))
        XCTAssertEqual(sent.count, 8)
        XCTAssertEqual(Set(sent), Set((Array(before.keys) + [new]).map(SyncRecordName.item)))
        for _ in 0..<3 {
            for mac in [b, a] { try await mac.sync() }
            for mac in macs { mac.clock.advance(by: 3_600) }
        }
        XCTAssertEqual(logs[0].items.flatMap { $0 }.count, 8)
        XCTAssertEqual(logs[1].items, [])
        var after = before.mapValues(\.digest)
        after[new] = try await onServer(new, for: a)?.digest
        try await assertWrapped(after, under: 2, macs)
        for (mac, shown) in zip(macs, shown) {
            XCTAssertEqual(try mac.shown.filter { !$0.contains("NEW") }, shown, mac.name)
        }

        try await b.rotate()
        for _ in 0..<3 { for mac in macs { try await mac.sync() } }
        XCTAssertEqual(logs.map { $0.items.flatMap { $0 }.count }, [8, 8])
        try await assertWrapped(after, under: 3, macs)
    }

    /// The App stops when CloudKit has taken some of the records, and another new epoch comes before it goes on, or none does.
    /// Whoever brought the last one saves all of them under it.
    func testAStopBetweenAnyTwoRecords() async throws {
        for again in [nil, 0, 1] {
            for taken in 0...3 {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], what = "\(again.map { macs[$0].name } ?? "nobody"), \(taken) taken"
                for index in 1...3 { try a.create("SYNTHETIC-\(index)") }
                try await assertSame(macs)
                let before = try await records(for: a).mapValues(\.digest), shown = try a.shown
                try await a.rotate()
                a.transport.failNext(.send, with: .timedOut, after: taken)
                try await a.sync()
                let epochs = try await records(for: a).values.map(\.epoch)
                XCTAssertEqual(epochs.count { $0 == 2 }, taken, what)
                try await a.relaunch()
                if let again { try await macs[again].rotate() }
                try await assertSame(macs, shown, what)
                try await assertWrapped(before, under: again == nil ? 2 : 3, macs, what)
            }
        }
    }

    /// The same after each commit of the cycle in turn, or its gate closes there.
    func testAStopAfterAnyCommitOfTheRewraps() async throws {
        func rotated() async throws -> (macs: [Mac], before: [SyncID: SyncDigest]) {
            let macs = try await library("A", "B")
            for index in 1...3 { try macs[0].create("SYNTHETIC-\(index)") }
            try await assertSame(macs)
            let before = try await records(for: macs[0]).mapValues(\.digest)
            try await macs[0].rotate()
            return (macs, before)
        }
        let undisturbed = try await rotated().macs[0], counting = SyncCommitObserver()
        try undisturbed.observe(counting)
        try await undisturbed.sync()
        try undisturbed.stopObserving(counting)
        XCTAssertGreaterThan(counting.count, 6)
        for closesTheGate in [false, true] {
            for last in 0..<counting.count {
                try await startOver()
                let (macs, before) = try await rotated(), a = macs[0], access = a.vault.deviceAccess, shown = try a.shown
                let what = "\(closesTheGate ? "closed" : "stopped") after \(last) commits"
                let observer = closesTheGate ? SyncCommitObserver { if $0 == last { access.invalidateAccount() } } : .init(allowing: last)
                try a.observe(observer)
                do { try await a.sync() } catch {}
                try a.stopObserving(observer)
                if closesTheGate { a.openGate() } else { try await a.relaunch() }
                // What was handed over when the gate closed is offered again by the next scheduled fetch at the latest.
                a.clock.advance(by: 300)
                try await assertSame(macs, shown, what)
                try await assertWrapped(before, under: 2, macs, what)
            }
        }
    }

    // MARK: What it meets

    /// B does not know of the new epoch yet and writes under the first one. A's save meets that version, takes it in, and
    /// saves that one under the new epoch, not its own.
    /// That B's head lists it does not stop the save, as it would a repair: that one brings nothing back.
    func testARewrapThatMeetsANewerVersion() async throws {
        for isListed in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = try a.create(Self.one), server = server
            try await assertSame(macs)
            let log = try await a.logged(), name = SyncRecordName.item(id), known = Set(server.records(in: Mac.libraryID).map(\.name))
            server.withhold(from: "B") { !known.contains($0) || $0 == SyncRecordName.tip.text }
            try await a.rotate()
            try await a.coordinator.refresh()
            if isListed { server.withhold(from: "A") { $0 == name.text } }
            try b.change(Self.one, to: "synthetic-second")
            try await b.sync()
            XCTAssertEqual(try record(name).epoch, 1)
            let written = try await onServer(id, for: b)?.digest
            if isListed {
                b.clock.advance(by: 60)
                try await b.send()
                try await a.coordinator.refresh()
                XCTAssertEqual(try a.vault.syncMissingItems(listedBy: [b.admission]), [try b.admission: [id]])
            }
            _ = try await a.coordinator.sendBatch()
            XCTAssertEqual(log.items, [[name]], "listed: \(isListed)")
            server.release(to: "A")
            try await a.sync()
            XCTAssertEqual(log.items, [[name], [name]], "listed: \(isListed)")
            XCTAssertEqual(try a.shown, ["\(Self.one) = synthetic-second, ask"])
            try await assertWrapped([id: try XCTUnwrap(written)], under: 2, [a])
            server.release(to: "B")
            try await assertSame(macs, ["\(Self.one) = synthetic-second, ask"])
            XCTAssertEqual(log.items.count, 2, "listed: \(isListed)")
        }
    }

    /// Another save of the same version under the older epoch came first. A tries again over that one. When it comes before
    /// every try, A leaves it for the next scheduled fetch.
    func testARewrapThatMeetsTheSameVersionUnderTheOlderEpoch() async throws {
        for meetings in [1, 100] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], id = try a.create(Self.one), server = server
            try await assertSame(macs)
            let log = try await a.logged(), older = try record(.item(id)), digest = try await onServer(id, for: a)?.digest
            try await a.rotate()
            let count = SyncReadCount()
            log.onSend { batch in
                if batch.saves.contains(where: { $0.name.text == older.name }), count.next() <= meetings {
                    server.insert(older, in: Mac.libraryID)
                }
            }
            try await a.sync()
            XCTAssertEqual(log.items.count, meetings == 1 ? 2 : SyncSendState.meetingLimit)
            log.onSend(nil)
            a.clock.advance(by: 300)
            try await assertSame(macs)
            try await assertWrapped([id: try XCTUnwrap(digest)], under: 2, macs, "\(meetings)")
            XCTAssertEqual(log.items.count, meetings == 1 ? 2 : SyncSendState.meetingLimit + 1)
        }
    }

    /// Without an answer CloudKit may have the record under either epoch, and both are in use. It goes again with the next
    /// scheduled fetch, which is no hour, unless it is an upload that ran out of time.
    func testARewrapWithoutAnAnswer() async throws {
        for isSaved in [false, true] {
            for isUpload in [false, true] {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], what = "saved \(isSaved), upload \(isUpload)"
                a.leavesOutOwnSaves = true
                let id = try a.create(Self.one, isUpload ? large() : "synthetic-value")
                try await assertSame(macs)
                let log = try await a.logged(), digest = try await onServer(id, for: a)?.digest
                func inUse() throws -> Set<UInt32> { try a.vault.syncWrapEpochs(libraryID: Mac.libraryID).items }
                try await a.rotate()
                XCTAssertEqual(try inUse(), [1], what)
                // The head of the new epoch goes before an upload.
                if isUpload { _ = try await a.coordinator.sendBatch() }
                XCTAssertEqual(log.items, [], what)
                a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
                try await a.sync()
                XCTAssertEqual(try inUse(), [1, 2], what)
                XCTAssertEqual(log.items, [[.item(id)]], what)
                try await a.send()
                XCTAssertEqual(log.items.count, 1, what)
                for step in 1...2 {
                    a.clock.advance(by: isUpload ? 1_800 : 150)
                    try await a.sync()
                    XCTAssertEqual(log.items.count, isUpload ? step : 2, what)
                }
                XCTAssertEqual(try inUse(), [2], what)
                try await assertSame(macs)
                try await assertWrapped([id: try XCTUnwrap(digest)], under: 2, macs, what)
                XCTAssertEqual(log.items.count, 2, what)
            }
        }
    }

    /// The answer to a save under the first epoch was lost, and its retry under the second one meets that record. That
    /// confirms the version under the first epoch, and what the retry used is forgotten. The Mac that rotated saves it again.
    func testAVersionConfirmedUnderTheOlderEpochIsSavedAgain() async throws {
        for rotator in 0...1 {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], what = "\(macs[rotator].name) rotated"
            for mac in macs { mac.leavesOutOwnSaves = true }
            let logs = [try await a.logged(), try await macs[1].logged()], id = try a.create(Self.one), name = SyncRecordName.item(id)
            a.transport.failNext(.send, with: .timedOut, after: 1)
            try await a.sync()
            let digest = try await onServer(id, for: a)?.digest
            try await macs[rotator].rotate()
            for mac in macs { try await mac.coordinator.refresh() }
            XCTAssertEqual(try a.vault.syncBuiltVersions().count, 1, what)
            // The retry, under the second epoch.
            a.clock.advance(by: 300)
            try await a.coordinator.refresh()
            _ = try await a.coordinator.sendBatch()
            XCTAssertEqual(logs[0].batches.last?.saves.map(\.epoch), [2], what)
            XCTAssertEqual(logs[0].items, [[name], [name]], what)
            XCTAssertTrue(try a.vault.syncBuiltVersions().isEmpty, what)
            XCTAssertEqual(try record(name).epoch, 1, what)
            XCTAssertEqual(try a.vault.syncWrapEpochs(libraryID: Mac.libraryID).items, [1], what)
            try await assertSame(macs)
            try await assertWrapped([id: try XCTUnwrap(digest)], under: 2, macs, what)
            XCTAssertEqual(logs.map { $0.items.count }, rotator == 0 ? [3, 0] : [2, 1], what)
            XCTAssertEqual(try a.vault.syncWrapEpochs(libraryID: Mac.libraryID).items, [2], what)
        }
    }

    /// A rewrap waits for no hour of a repair, and begins none.
    func testARewrapHasNoHour() async throws {
        let macs = try await library("A", "B"), a = macs[0], first = try a.create(Self.one), second = try a.create("SYNTHETIC-TWO")
        try await assertSame(macs)
        let log = try await a.logged(), names = [first, second].map(SyncRecordName.item)
        func sends() -> [Int] { names.map { name in log.items.flatMap { $0 }.count { $0 == name } } }
        func remove() { for name in names { server.deleteRecord(named: name.text, in: Mac.libraryID) } }
        server.deleteRecord(named: names[0].text, in: Mac.libraryID)
        try await a.sync()
        XCTAssertEqual(sends(), [1, 0])
        try await a.rotate()
        try await a.sync()
        XCTAssertEqual(sends(), [2, 1])
        remove()
        try await a.sync()
        XCTAssertEqual(sends(), [2, 2], "the first one's hour goes on")
        a.clock.advance(by: 3_600)
        try await a.sync()
        XCTAssertEqual(sends(), [3, 2])
        try await assertSame(macs)
    }

    /// CloudKit refuses the record for its size, alone. It is not tried again before the next scheduled fetch, and stays.
    func testARewrapThatIsTooLarge() async throws {
        let macs = try await library("A", "B"), a = macs[0], id = try a.create(Self.one)
        try await assertSame(macs)
        let log = try await a.logged(), digest = try await onServer(id, for: a)?.digest
        try await a.rotate()
        a.transport.failNext(.send, with: .tooLarge)
        try await a.sync()
        XCTAssertEqual(log.items.count, 1)
        a.clock.advance(by: 300)
        try await assertSame(macs)
        XCTAssertEqual(log.items.count, 2)
        try await assertWrapped([id: try XCTUnwrap(digest)], under: 2, macs)
    }

    /// CloudKit refuses several of them together for their size, which says nothing about each: they go in halves, in the same
    /// cycle.
    func testRewrapsThatAreTooLargeTogetherGoInHalves() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for index in 1...4 { try a.create("SYNTHETIC-\(index)") }
        try await assertSame(macs)
        let log = try await a.logged(), before = try await records(for: a).mapValues(\.digest)
        try await a.rotate()
        a.transport.failNext(.send, with: .tooLarge)
        try await a.send()
        XCTAssertEqual(log.items.map(\.count), [4, 2, 2])
        try await assertSame(macs)
        try await assertWrapped(before, under: 2, macs)
        XCTAssertEqual(log.items.count, 3)
    }

    // MARK: Who saves it

    /// B has a version that A, which brought the epoch, never saw. B leaves it to A until A's head says what A lacks, and
    /// saves only that. C has it from B, and finds it done.
    func testAnotherMemberSavesWhatTheRotatorLacks() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], server = server
        let kept = try a.create("SYNTHETIC-KEPT")
        try await assertSame(macs)
        let theirs = try b.create("SYNTHETIC-THEIRS"), name = SyncRecordName.item(theirs).text
        server.withhold(from: "A") { $0 == name }
        var logs = [SyncSendLog]()
        for mac in macs { try await mac.sync() }
        for mac in macs { logs.append(try await mac.logged()) }
        let digests = try await records(for: b).mapValues(\.digest)
        XCTAssertEqual(digests.count, 2)
        try await a.rotate()
        for _ in 0..<2 { for mac in [b, c] { try await mac.sync() } }
        XCTAssertEqual(logs[1].items + logs[2].items, [])
        // Its last head is a minute old.
        a.clock.advance(by: 60)
        try await a.sync()
        XCTAssertEqual(logs[0].items, [[.item(kept)]])
        for _ in 0..<2 { for mac in [b, c, a] { try await mac.sync() } }
        XCTAssertEqual(logs[1].items, [[.item(theirs)]])
        XCTAssertEqual(logs[2].items, [])
        XCTAssertEqual(logs[0].items.count, 1)
        server.release(to: "A")
        try await assertSame(macs)
        try await assertWrapped(digests, under: 2, macs)
        XCTAssertEqual(logs.map(\.items.count), [1, 1, 0])
    }

    /// Of a library that never had another epoch nothing is saved again, and a Mac that joins later finds nothing to do.
    func testNothingIsSavedAgainWithoutANewEpoch() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C")
        try a.create(Self.one)
        try await assertSame(macs)
        let logs = [try await a.logged(), try await macs[1].logged()]
        try await a.add(c)
        try await c.join(addedBy: a)
        let last = try await c.logged()
        try await assertSame(macs + [c])
        XCTAssertEqual((logs + [last]).map(\.items), [[], [], []])
    }

    // MARK: After a choice at a fork

    /// The last head of the rotator that C has read is about the branch that C then leaves, under an epoch with the number of
    /// the newest one here. What that head lacks says nothing: C waits for one about this branch, and saves nothing then.
    func testAHeadOfTheRotatorAboutTheBranchLeftSaysNothing() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], server = server, id = try a.create(Self.one)
        for _ in 0..<2 {
            for mac in macs {
                mac.clock.advance(by: 60)
                try await mac.sync()
            }
        }
        let known = Set(server.records(in: Mac.libraryID).map(\.name))
        server.withhold(from: "B") { !known.contains($0) || $0 == SyncRecordName.tip.text }
        let left = try await a.rotate(), stale = try await b.signedHead(100, at: left.position, digest: left.digest, epoch: 2)
        insert(try await a.sealed(stale))
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.keptHead(b.admission)?.digest, stale.digest)
        server.ignoresChangeTags = true
        let taken = try await b.rotate()
        server.ignoresChangeTags = false
        let log = try await c.logged(isFresh: true), forks = try await c.coordinator.openForks
        try await c.coordinator.choose(try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == taken.digest }), using: .allow)
        try await c.sync()
        XCTAssertEqual(try record(.item(id)).epoch, 1)
        XCTAssertEqual(log.items, [])
        let there = try await onServer(id, for: b)
        insert(try await b.head(101, listing: [try XCTUnwrap(there).listing]))
        try await c.sync()
        XCTAssertEqual(try c.keptHead(b.admission)?.counter, 101)
        XCTAssertEqual(log.items, [])
        insert(try await b.head(102))
        try await c.sync()
        XCTAssertEqual(log.items, [[.item(id)]])
        XCTAssertEqual(try record(.item(id)).epoch, 2)
    }

    /// C has seen a record under the third epoch, on a branch that the person then leaves. The branch taken ends below that
    /// one. The record counts as one under an older epoch and is saved once under the newest. A version that was first
    /// written under the later epoch would be taken by nobody, and is not saved.
    func testARecordOfABranchThatWasLeftIsSavedOnce() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], server = server
        let old = try a.create("SYNTHETIC-OLD")
        try await assertSame(macs)
        let known = Set(server.records(in: Mac.libraryID).map(\.name))
        server.withhold(from: "B") { !known.contains($0) || $0 == SyncRecordName.tip.text }
        for _ in 0..<2 { try await a.rotate() }
        let new = try a.create("SYNTHETIC-NEW")
        for mac in [a, c, a, c] { try await mac.sync() }
        XCTAssertEqual(try record(.item(old)).epoch, 3)
        server.ignoresChangeTags = true
        let taken = try await b.add(try mac("D"))
        server.ignoresChangeTags = false
        let log = try await c.logged(isFresh: true)
        let forks = try await c.coordinator.openForks
        try await c.coordinator.choose(try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == taken.digest }), using: .allow)
        try await c.sync()
        let newest = try await c.pass.chain.state.newestEpoch
        XCTAssertEqual(newest, 2)
        for _ in 0..<3 {
            try await c.sync()
            c.clock.advance(by: 3_600)
        }
        XCTAssertEqual(log.items, [[.item(old)]])
        XCTAssertEqual(try record(.item(old)).epoch, 2)
        XCTAssertEqual(try record(.item(new)).epoch, 3)
        let status = try await c.status
        XCTAssertEqual([status.olderEpochCount, status.repairCount], [1, 0])
    }
}
