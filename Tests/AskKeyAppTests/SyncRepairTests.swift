import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Repair of what CloudKit lost or returns in an older state (credential-sync spec → Sending → Repair). Two to four
/// coordinators over one server, with real Vaults, each on a manual clock. What is never overwritten is in
/// `SyncRepairTests+Guards.swift`, a read of the whole zone in `+Zone`, statements in `+Statements`, and lost answers and
/// stops in `+Stops`. Synthetic values only.
final class SyncRepairTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac
    static let one = "SYNTHETIC-ONE"

    /// What a server, or another writer to the account, does to a record.
    enum Damage: CaseIterable {
        case deleted, rolledBack, olderWrap
    }

    /// A credential of A's in its second version, which is under the second epoch.
    struct Subject {
        let macs: [Mac], logs: [SyncSendLog]
        let id: SyncID
        /// The version that every Mac has, and its digest.
        let digest: SyncDigest
        /// The records before that: the first version, and the second one under the first epoch.
        let older: SyncFetchedRecord, olderWrap: SyncFetchedRecord

        var name: SyncRecordName { .item(id) }
        /// How often each Mac has sent the record.
        @MainActor var sends: [Int] { logs.map { $0.items.flatMap { $0 }.count { $0 == name } } }
    }

    static let shown = ["\(one) = synthetic-second, ask"]

    /// Their fetches leave out what they save themselves, as CKSyncEngine's do. One more member never comes back, so nobody
    /// retires the first epoch (`SyncRetirementTests`), and what the server returns under it still opens.
    func subject(_ names: String..., value: String = "synthetic-second") async throws -> Subject {
        let macs: [Mac] = switch names.count {
        case 2: try await library(names[0], names[1], "Away").dropLast()
        default: try await library(names[0], names[1], names[2], "Away").dropLast()
        }
        for mac in macs { mac.leavesOutOwnSaves = true }
        let a = macs[0], id = try a.create(Self.one)
        try await assertSame(macs)
        let older = try record(.item(id))
        try a.change(Self.one, to: value)
        try await assertSame(macs)
        let olderWrap = try record(.item(id)), there = try await onServer(id, for: a), version = try XCTUnwrap(there)
        try await a.rotate()
        for mac in macs { try await mac.coordinator.refresh() }
        insert(try await a.sealed(version, epoch: 2))
        var logs = [SyncSendLog]()
        for mac in macs { logs.append(try await mac.logged()) }
        try await assertSame(macs)
        for log in logs { log.clear() }
        return Subject(macs: macs, logs: logs, id: id, digest: version.digest, older: older, olderWrap: olderWrap)
    }

    func damage(_ subject: Subject, _ how: Damage) {
        switch how {
        case .deleted: server.deleteRecord(named: subject.name.text, in: Mac.libraryID)
        case .rolledBack: insert(subject.older)
        case .olderWrap: insert(subject.olderWrap)
        }
    }

    /// CloudKit has the version again, under the newest epoch.
    func assertWhole(_ subject: Subject, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws {
        let there = try await onServer(subject.id, for: subject.macs[0]), epoch = try? record(subject.name).epoch
        XCTAssertEqual(there?.digest, subject.digest, message, file: file, line: line)
        XCTAssertEqual(epoch, 2, message, file: file, line: line)
    }

    func advance(_ macs: [Mac], by interval: TimeInterval) { for mac in macs { mac.clock.advance(by: interval) } }

    // MARK: What is repaired

    /// Whoever comes first saves it again, also what another member wrote, and the other one finds it whole.
    func testEachDamageIsRepairedOnceByOneMember() async throws {
        for how in Damage.allCases {
            for first in 0...1 {
                try await startOver()
                let subject = try await subject("A", "B"), order = first == 0 ? subject.macs : subject.macs.reversed()
                damage(subject, how)
                for _ in 0..<3 { for mac in order { try await mac.sync() } }
                XCTAssertEqual(subject.sends, first == 0 ? [1, 0] : [0, 1], "\(how), \(first)")
                try await assertWhole(subject, "\(how), \(first)")
                try await assertSame(subject.macs, Self.shown)
                XCTAssertEqual(subject.sends.reduce(0, +), 1, "\(how), \(first)")
            }
        }
    }

    /// Both have seen the damage before either repairs it. The second save meets the first one's, and leaves it.
    func testTwoMembersAtOnceMakeOneRepair() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs
            damage(subject, how)
            for mac in macs { try await mac.coordinator.refresh() }
            try await macs[0].send()
            let saved = try record(subject.name)
            try await macs[1].send()
            XCTAssertEqual(subject.sends, [1, 1], "\(how)")
            for _ in 0..<3 {
                advance(macs, by: 3_600)
                for mac in macs { try await mac.sync() }
            }
            XCTAssertEqual(subject.sends, [1, 1], "\(how)")
            XCTAssertEqual(try record(subject.name), saved, "\(how)")
            try await assertWhole(subject, "\(how)")
            try await assertSame(macs, Self.shown)
        }
    }

    /// Every item that CloudKit has: credentials, a group, a deletion, a branch and its cleanup. Each comes back as it was,
    /// from both of what a server can do without a key.
    func testEveryKindOfVersionIsRepaired() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        var history: [String: [SyncFetchedRecord]] = [:]
        func note() {
            for record in server.records(in: Mac.libraryID) where record.name.hasPrefix("i") && history[record.name]?.last != record {
                history[record.name, default: []].append(record)
            }
        }
        func assertRepaired(_ damage: (String, [SyncFetchedRecord]) -> Void, _ message: String) async throws {
            let shown = try a.shown, conflicts = try a.vault.syncConflicts().map(\.itemID)
            for (name, records) in history.sorted(by: { $0.key < $1.key }) { damage(name, records) }
            advance(macs, by: 3_600)
            for _ in 0..<3 { for mac in macs { try await mac.sync() } }
            let after = server.records(in: Mac.libraryID).filter { $0.name.hasPrefix("i") }
            XCTAssertEqual(Set(after.map(\.name)), Set(history.keys), message)
            for record in after {
                let last = try XCTUnwrap(history[record.name]?.last), name = try XCTUnwrap(SyncRecordName(text: record.name))
                let old = try await version(name, last.body, under: UInt32(last.epoch), on: a)
                let new = try await version(name, record.body, under: UInt32(record.epoch), on: a)
                XCTAssertEqual(old.digest, new.digest, "\(message) \(record.name)")
            }
            XCTAssertEqual(try a.shown, shown, message)
            XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), conflicts, message)
        }
        func assertEachIsRepaired(_ message: String) async throws {
            note()
            try await assertRepaired({ name, _ in self.server.deleteRecord(named: name, in: Mac.libraryID) }, "deleted, \(message)")
            try await assertRepaired({ _, records in if records.count > 1 { self.insert(records[0]) } }, "rolled back, \(message)")
        }

        for name in ["KEPT", "GONE", "BOTH"] { try a.create("SYNTHETIC-\(name)") }
        try a.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .accepted)
        try await assertSame(macs)
        note()
        try a.change("SYNTHETIC-KEPT", to: "synthetic-second")
        try a.delete("SYNTHETIC-GONE")
        try await assertSame(macs)
        note()
        for mac in macs { try mac.change("SYNTHETIC-BOTH", to: "synthetic-\(mac.name)") }
        try await assertConflict(on: try a.item("SYNTHETIC-BOTH"), macs)
        try await assertEachIsRepaired("a branch")
        let branches = history.count
        try a.decide(.keepThisMacs)
        try await assertSame(macs)
        try await assertEachIsRepaired("a cleanup")
        XCTAssertEqual([branches, history.count], [5, 5])
        try await assertSame(macs)
    }

    /// The version in the record `name` with this body.
    private func version(_ name: SyncRecordName, _ body: Data?, under epoch: UInt32, on mac: Mac) async throws -> SyncItemVersion {
        let keys = try await mac.pass.keyring.epochKeys, key = try XCTUnwrap(keys[epoch])
        let opened = try SyncItemVersion.open(
            record: try XCTUnwrap(body), name: name, libraryID: Mac.libraryID, formatVersion: 1, epoch: Int64(epoch),
            contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Mac.libraryID, epoch: epoch))
        guard case .current(let version) = opened else { throw SyncTransportError.other }
        return version
    }

    /// The versions of the item that `mac` has sent, in order.
    func sent(_ subject: Subject, by mac: Mac, _ log: SyncSendLog) async throws -> [SyncDigest] {
        var digests = [SyncDigest]()
        for save in log.batches.flatMap(\.saves) where save.name == subject.name {
            digests.append(try await version(save.name, save.body, under: save.epoch, on: mac).digest)
        }
        return digests
    }

    // MARK: How often

    /// The record is damaged again as soon as it is repaired, for three hours. Each member repairs it once in each hour, and
    /// the status counts it from the second hour on, until it stays.
    func testAServerThatDamagesARecordAgainGetsOneRepairInAnHour() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs
            for step in 0..<12 {
                for mac in macs {
                    damage(subject, how)
                    try await mac.sync()
                    let status = try await mac.status, isFirst = step < 4
                    XCTAssertEqual(status.repeatedRepairCount, isFirst ? 0 : 1, "\(how), step \(step), \(mac.name)")
                    XCTAssertEqual(status.repairCount, step % 4 == 0 ? 0 : 1, "\(how), step \(step), \(mac.name)")
                    XCTAssertEqual(status.waitingCount, 0)
                }
                XCTAssertEqual(subject.sends, [step / 4 + 1, step / 4 + 1], "\(how), step \(step)")
                advance(macs, by: 900)
            }
            damage(subject, how)
            for _ in 0..<2 {
                for mac in macs { try await mac.sync() }
                advance(macs, by: 3_600)
            }
            XCTAssertEqual(subject.sends, [4, 3], "\(how)")
            try await assertWhole(subject)
            try await assertSame(macs, Self.shown)
            for mac in macs {
                let status = try await mac.status
                XCTAssertEqual([status.repairCount, status.repeatedRepairCount], [0, 0], "\(how), \(mac.name)")
            }
        }
    }

    /// The hour goes on after a relaunch. A clock that was set back ends it, or nothing would be repaired for a day.
    func testTheHourIsKeptAndEndsWithAClockSetBack() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0]
        damage(subject, .deleted)
        try await a.sync()
        XCTAssertEqual(subject.sends, [1, 0])
        damage(subject, .rolledBack)
        let second = try await a.logged()
        XCTAssertEqual(second.items, [])
        a.clock.advance(by: 3_599)
        try await a.sync()
        XCTAssertEqual(second.items, [])
        a.clock.advance(by: 1)
        try await a.sync()
        XCTAssertEqual(second.items, [[subject.name]])

        damage(subject, .rolledBack)
        a.clock.advance(by: -86_400)
        for count in [2, 2] {
            try await a.sync()
            XCTAssertEqual(second.items.count, count)
            damage(subject, .rolledBack)
        }
        a.clock.advance(by: 3_600)
        try await a.sync()
        XCTAssertEqual(second.items.count, 3)
        try await assertWhole(subject)
    }

    // MARK: With this Mac's own changes

    /// A credential whose repair is due is edited between two turns. Its new version goes, once, and nothing that an earlier
    /// repair left takes it for one.
    func testAChangeBetweenTwoTurnsTakesThePlaceOfTheRepair() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), a = subject.macs[0]
            damage(subject, how)
            try await a.sync()
            XCTAssertEqual(subject.sends, [1, 0], "\(how)")
            a.clock.advance(by: 3_600)
            damage(subject, how)
            // A statement goes first, in a turn of its own.
            let statement = try await a.pass.chain.path[0].recordName
            server.deleteRecord(named: statement.text, in: Mac.libraryID)
            try await a.coordinator.refresh()
            var status = try await a.status
            XCTAssertEqual([status.repairCount, status.waitingCount], [2, 0], "\(how)")
            subject.logs[0].clear()
            _ = try await a.coordinator.sendBatch()
            XCTAssertEqual(subject.logs[0].batches.map { $0.saves.map(\.name) }, [[statement]], "\(how)")
            try a.change(Self.one, to: "synthetic-third")
            try await a.send()
            XCTAssertEqual(subject.sends, [1, 0], "\(how)")
            XCTAssertEqual(subject.logs[0].headCount, 1, "the repair that is no longer due ends no cycle")
            status = try await a.status
            XCTAssertEqual([status.repairCount, status.waitingCount], [0, 0], "\(how)")
            a.clock.advance(by: 3_600)
            try await a.sync()
            XCTAssertEqual(subject.sends, [1, 0], "\(how)")
            try await assertSame(subject.macs, ["\(Self.one) = synthetic-third, ask"])
        }
    }

    /// Repairs go after this Mac's own changes of their class and kind: a lost deletion with the deletions, any other after
    /// what the person has just made.
    func testRepairsGoAfterThisMacsOwnChanges() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for name in ["DAMAGED", "GONE", "HIDDEN"] { try a.create("SYNTHETIC-\(name)") }
        try await assertSame(macs)
        let gone = try name(a, "SYNTHETIC-GONE"), damaged = try name(a, "SYNTHETIC-DAMAGED"), hidden = try name(a, "SYNTHETIC-HIDDEN")
        try a.delete("SYNTHETIC-GONE")
        try await assertSame(macs)
        let log = try await a.logged()
        for name in [gone, damaged] { server.deleteRecord(named: name.text, in: Mac.libraryID) }
        try a.set("SYNTHETIC-HIDDEN", .hidden)
        let new = try a.create("SYNTHETIC-NEW", String(repeating: "x", count: 5_000))
        try await a.sync()
        XCTAssertEqual(log.items, [[hidden, gone, .item(new), damaged]])
        try await assertSame(macs)
    }

    /// The same for a version of this Mac's that has given way to something once.
    func testARepairGoesAfterAVersionThatGaveWay() {
        func send(_ name: String, restricts: Bool = false, isRepair: Bool = false) -> SyncQueuedSend {
            SyncQueuedSend(itemID: Mac.id(name), digest: Mac.digest(name), byteCount: 10, restricts: restricts, restrictionOnly: false,
                           target: .new, isRepair: isRepair)
        }
        let own = send("own"), gaveWay = send("gave way"), repair = send("repair", isRepair: true)
        let deletion = send("deletion", restricts: true, isRepair: true)
        var state = SyncSendState()
        state.leaveUnanswered(gaveWay, .cancelled, hasYielded: true, at: Date())
        XCTAssertEqual(state.ordered([gaveWay, own, repair, deletion]), [deletion, own, gaveWay, repair])
    }
}
