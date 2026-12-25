import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Retiring an epoch (credential-sync spec → Sending → Retiring an epoch). Two or three coordinators over one server, with
/// real Vaults, each on a manual clock. What keeps an epoch in use is in `SyncRotationTests+Records.swift`, a stop and a
/// choice at a fork in `SyncRetirementTests+Stops.swift`. Synthetic values only.
final class SyncRetirementTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac
    static let one = "SYNTHETIC-ONE"
    static let shown = ["\(one) = synthetic-value, ask"]

    /// The epochs whose keys `mac` holds in memory.
    func held(by mac: Mac) async throws -> [UInt32] { try await mac.pass.keyring.epochKeys.keys.sorted() }

    /// Those that each of its stored envelopes holds, opened anew.
    func stored(by mac: Mac) async throws -> [[UInt32]] {
        let binding = try XCTUnwrap(mac.vault.syncBinding()?.id), chain = try await mac.pass.chain
        return try mac.vault.syncChainRows(binding: binding).envelopes.map { own in
            let envelope = try SyncEnvelope(bytes: own.bytes)
            let opened = try envelope.open(identity: mac.identity, purpose: own.statement == nil ? .member : .local,
                                           transcript: own.transcript.flatMap(SyncDigest.init(rawValue:)), libraryID: Mac.libraryID)
            let statement = try XCTUnwrap(chain.admitted.values.first {
                own.statement.map { [digest = $0.digest] in $0 == digest.rawValue } ?? $0.envelopes.contains { $0.digest == envelope.digest }
            })
            return try opened.accept(statement, signerCard: XCTUnwrap(SyncChainPass.signerCard(of: statement, on: chain))).epochKeys.keys.sorted()
        }.sorted { $0.count < $1.count }
    }

    /// `mac` holds these keys, in memory and stored, lacks no envelope, and still does after a relaunch.
    func assertHolds(_ epochs: [UInt32], _ mac: Mac, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws {
        for isRelaunched in [false, true] {
            if isRelaunched {
                try await mac.relaunch()
                try await mac.coordinator.refresh()
            }
            let what = "\(mac.name), relaunched: \(isRelaunched) \(message)"
            let held = try await held(by: mac), stored = try await stored(by: mac), pass = try await mac.pass
            XCTAssertEqual(held, epochs, what, file: file, line: line)
            XCTAssertEqual(Set(stored.flatMap { $0 }), Set(epochs), what, file: file, line: line)
            XCTAssertEqual(pass.missingEnvelopes, [], what, file: file, line: line)
            XCTAssertTrue(pass.allowsBuilding, what, file: file, line: line)
        }
    }

    /// Every Mac has read what the others sent, their heads included, which go at most once in a minute. They show the same
    /// library.
    func settle(_ macs: [Mac], _ shown: [String]? = nil, _ message: String = "", file: StaticString = #filePath,
                line: UInt = #line) async throws {
        for _ in 0..<2 {
            for mac in macs { mac.clock.advance(by: 60) }
            for mac in macs { try await mac.sync(file: file, line: line) }
        }
        try await assertSame(macs, shown, message, file: file, line: line)
    }

    /// Appends the Rotate that the builder makes, whose envelopes hold the epochs in use.
    @discardableResult
    func rotate(by mac: Mac) async throws -> SyncStatement {
        let vault = mac.vault
        return try await mac.coordinator.append { try $0.draft(for: .rotate, in: vault) }
    }

    /// A and B, or more, with one credential of A's and a second epoch, under which every record and every head is, and with
    /// the first one retired on each.
    func retired(_ names: String...) async throws -> (macs: [Mac], id: SyncID) {
        let macs = names.count == 2 ? try await library(names[0], names[1]) : try await library(names[0], names[1], names[2])
        let id = try macs[0].create(Self.one)
        try await settle(macs)
        try await rotate(by: macs[0])
        try await settle(macs)
        for mac in macs { try await assertHolds([2], mac) }
        return (macs, id)
    }

    // MARK: When

    /// A Mac lets go of the first epoch in the fetch that shows it every record and every member's head under the second,
    /// and not before. It keeps one envelope, which holds the rest.
    func testAnEpochGoesWithTheLastHeadUnderIt() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        try a.create(Self.one)
        try await settle(macs)
        try await rotate(by: a)
        a.clock.advance(by: 60)
        try await a.sync()
        try await assertHolds([1, 2], a, "B's head is under the first")
        var status = try await a.status
        XCTAssertEqual(status.membersBehind, [try b.admission])
        XCTAssertEqual(status.olderEpochCount, 0)
        b.clock.advance(by: 60)
        try await b.sync()
        let held = try await held(by: b)
        XCTAssertEqual(held, [1, 2], "its own head was, when it fetched")
        try await a.coordinator.refresh()
        try await b.coordinator.refresh()
        for mac in macs {
            try await assertHolds([2], mac)
            let stored = try await stored(by: mac)
            XCTAssertEqual(stored, [[2]])
            status = try await mac.status
            XCTAssertEqual(status.membersBehind, [])
        }
        try await settle(macs, Self.shown)
    }

    /// Everything goes on without the key: changes, further new epochs, whose envelopes hold no retired one, a Mac that joins,
    /// and the removal of one. Every Mac shows the same library after each.
    func testTheLibraryGoesOnWithoutTheKey() async throws {
        let (two, _) = try await retired("A", "B"), a = two[0], b = two[1], c = try mac("C")
        try b.change(Self.one, to: "synthetic-second")
        try await settle(two, ["\(Self.one) = synthetic-second, ask"])
        for epoch in 3...5 as ClosedRange<UInt32> {
            let rotator = epoch % 2 == 0 ? a : b, other = epoch % 2 == 0 ? b : a
            let statement = try await rotate(by: rotator)
            let envelopes = try statement.envelopes(fromField: XCTUnwrap(try record(statement.recordName).envelopes))
            let index = try XCTUnwrap(statement.envelopes.firstIndex { try $0.recipient == other.admission })
            let opened = try envelopes[index].open(identity: other.identity, purpose: .member, transcript: nil, libraryID: Mac.libraryID)
            XCTAssertEqual(try opened.accept(statement, signerCard: rotator.card).epochKeys.keys.sorted(), [epoch - 1, epoch])
            try await settle(two, ["\(Self.one) = synthetic-second, ask"])
            for mac in two { try await assertHolds([epoch], mac) }
        }
        try await a.add(c, holding: [5])
        try await c.join(addedBy: a)
        let three = two + [c]
        try await settle(three, ["\(Self.one) = synthetic-second, ask"])
        try c.change(Self.one, to: "synthetic-third")
        try await settle(three, ["\(Self.one) = synthetic-third, ask"])
        let vault = a.vault, target = try b.admission
        try await a.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
        try await settle([a, c], ["\(Self.one) = synthetic-third, ask"])
        for mac in [a, c] { try await assertHolds([6], mac) }
    }

    /// The server returns every statement with its envelopes, and the records of the first epoch are not there any more. The
    /// key does not come back.
    func testStatementsThatComeAgainBringNoKeyBack() async throws {
        let (macs, _) = try await retired("A", "B")
        for mac in macs {
            let statements = server.records(in: Mac.libraryID).filter { $0.name.hasPrefix("s_") }
            for statement in statements { insert(statement) }
            server.expireChangeTokens(in: Mac.libraryID)
            try await mac.coordinator.refresh()
            try await assertHolds([2], mac)
        }
        try await settle(macs, Self.shown)
    }

    /// The last head of A's that B has read is under the first epoch, so the envelopes of B's next new epoch hold that one too,
    /// and bring it back to A, which had retired it. A keeps it while something of its own waits, and lets go of it again after
    /// that. A relaunch changes nothing about either.
    func testAnEpochThatALaterOneBringsBackGoesAgain() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], head = SyncRecordName.head(a.member.headID).text
        try a.create(Self.one)
        try await settle(macs)
        server.withhold(from: "B") { $0 == head }
        try await rotate(by: a)
        for _ in 0..<2 {
            for mac in macs {
                mac.clock.advance(by: 60)
                try await mac.sync()
            }
        }
        try await assertHolds([2], a)
        try await assertHolds([1, 2], b)
        try await rotate(by: b)
        try a.create("SYNTHETIC-TWO")
        try await a.coordinator.refresh()
        try await assertHolds([1, 2, 3], a)
        server.release(to: "B")
        try await settle(macs, ["\(Self.one) = synthetic-value, ask", "SYNTHETIC-TWO = synthetic-value, ask"])
        for mac in macs { try await assertHolds([3], mac) }
    }

    // MARK: What keeps it

    /// C is away. It keeps the first epoch for all, writes under it, and comes back.
    func testAMemberThatIsAwayKeepsTheEpoch() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], server = server
        try a.create(Self.one)
        try await settle(macs)
        let known = Set(server.records(in: Mac.libraryID).map(\.name))
        server.withhold(from: "C") { !known.contains($0) || $0 == SyncRecordName.tip.text }
        for _ in 0..<2 {
            try await rotate(by: a)
            try await settle([a, b])
        }
        // Nothing is under the second one. C may still learn of that one alone, and write under it.
        for mac in [a, b] { try await assertHolds([1, 2, 3], mac) }
        let status = try await a.status
        XCTAssertEqual(status.membersBehind, [try c.admission])
        try c.create("SYNTHETIC-TWO")
        try await c.sync()
        try await a.sync()
        server.release(to: "C")
        try await settle(macs, Self.shown + ["SYNTHETIC-TWO = synthetic-value, ask"])
        for mac in macs { try await assertHolds([3], mac) }
    }

    /// The envelopes of a statement that is signed and not sent hold the first epoch. The Mac that it adds counts as well,
    /// until its first head is here.
    func testAStoredStatementAndANewMemberKeepTheEpoch() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), consent = try await b.consent(toAdd: c)
        try a.create(Self.one)
        try await settle(macs)
        try await rotate(by: a)
        for mac in macs {
            mac.clock.advance(by: 60)
            try await mac.sync()
        }
        b.transport.failNext(.send, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.add(c, approvedBy: consent) }
        for _ in 0..<2 { try await b.coordinator.refresh() }
        let held = try await held(by: b)
        XCTAssertEqual(held, [1, 2])
        let added = try await b.coordinator.finishAppend()
        XCTAssertNotNil(added)
        try await settle(macs, Self.shown)
        for mac in macs { try await assertHolds([1, 2], mac) }
        try await c.join(addedBy: b)
        try await settle(macs + [c], Self.shown)
        for mac in macs + [c] { try await assertHolds([2], mac) }
    }

    /// A Mac that was removed keeps nothing. What it still writes under the first epoch is set aside on the Macs that have
    /// retired it, and nothing is written over that.
    func testAMacRemovedForGoodKeepsNothing() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], vault = a.vault
        try a.create(Self.one)
        try await settle(macs)
        let target = try c.admission, late = try await c.item(Mac.id("late"), [(c, 100)], "SYNTHETIC-LATE")
        let id = try a.item(Self.one), over = try await c.item(id, [(a, 1), (c, 101)], Self.one, "synthetic-late")
        try await a.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
        try await settle([a, b], Self.shown)
        for mac in [a, b] { try await assertHolds([2], mac) }
        for record in [late, over] { insert(record) }
        for _ in 0..<3 {
            try await settle([a, b], Self.shown)
            for mac in [a, b] { mac.clock.advance(by: 3_600) }
        }
        for mac in [a, b] { XCTAssertEqual(Set(try mac.setAside), [late.name, over.name]) }
        XCTAssertEqual(try record(.item(id)).body, over.body)
    }

    /// A held version stays under its epoch until the person has decided and its record is gone or replaced.
    func testAHeldVersionKeepsItsEpoch() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], vault = a.vault
        try await settle(macs)
        let target = try c.admission, late = try await c.item(Mac.id("late"), [(c, 100)], "SYNTHETIC-LATE")
        try await a.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
        insert(late)
        try await settle([a, b], [])
        for mac in [a, b] {
            XCTAssertEqual(try mac.vault.syncHolds().map(\.itemID), [Mac.id("late")], mac.name)
            try await assertHolds([1, 2], mac)
        }
        try a.vault.decideSyncHolds([try XCTUnwrap(a.vault.syncHolds().first)], choice: .keep,
                                    renameSuffix: { _, number in "\(number)" }, using: .allow)
        try await settle([a, b], ["SYNTHETIC-LATE = synthetic-value, ask"])
        XCTAssertEqual(try record(.item(Mac.id("late"))).epoch, 2)
        for mac in [a, b] { try await assertHolds([2], mac) }
    }

    /// The person discards the version. The deletion that says so goes under the newest epoch, and nothing keeps the older one.
    func testAVersionThatIsDiscardedKeepsNothing() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        try await settle(macs)
        let late = Mac.id("late"), version = try await c.item(late, [(c, 100)], "SYNTHETIC-LATE"), vault = a.vault, target = try c.admission
        try await a.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
        insert(version)
        try await settle([a, b], [])
        for mac in [a, b] {
            try mac.vault.decideSyncHolds([try XCTUnwrap(mac.vault.syncHolds().first)], choice: .discard,
                                          renameSuffix: { _, number in "\(number)" }, using: .allow)
        }
        for _ in 0..<2 { for mac in [a, b] { try await mac.sync() } }
        let there = try await onServer(late, for: a)
        XCTAssertEqual(there?.contentFormat, SyncItemVersion.tombstoneFormat)
        XCTAssertEqual(try record(.item(late)).epoch, 2)
        for mac in [a, b] { try await assertHolds([2], mac) }
    }

    /// The original covers a branch that comes after it, so no Mac has an item row for the branch, whose record nobody saves
    /// again. Its epoch stays until the record goes, whether a fetch reports that or a read of the whole zone does not name it.
    func testARecordWithoutAnItemRowKeepsItsEpoch() async throws {
        for expires in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = try a.create(Self.one), branch = Mac.id("branch")
            let shown = ["\(Self.one) = synthetic-second, ask"], what = "expires: \(expires)"
            try await settle(macs)
            try b.change(Self.one, to: "synthetic-second")
            try await settle(macs, shown, what)
            let original = try await onServer(id, for: b), counter = try XCTUnwrap(original).vector.counter(for: b.identity.deviceID)
            insert(try await b.sealed(b.version(branch, [(b, counter)], kind: .branch, origin: id, content: Mac.content(Self.one, "synthetic-left"))))
            try await settle(macs, shown, what)
            try await rotate(by: a)
            try await settle(macs, shown, what)
            XCTAssertEqual(try record(.item(id)).epoch, 2, what)
            XCTAssertEqual(try record(.item(branch)).epoch, 1, what)
            for mac in macs { try await assertHolds([1, 2], mac, what) }
            server.deleteRecord(named: SyncRecordName.item(branch).text, in: Mac.libraryID)
            if expires { server.expireChangeTokens(in: Mac.libraryID) }
            for _ in 0..<2 { for mac in macs { try await mac.sync() } }
            for mac in macs { try await assertHolds([2], mac, what) }
        }
    }

    /// The version of a Mac that leaves stays staged until the final head that names it is here, and its epoch stays with it.
    /// The Rotate that follows brings another one, and the version goes under that.
    func testAStagedVersionOfALeaverKeepsItsEpoch() async throws {
        let (macs, _) = try await retired("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let version = try c.version(Mac.id("staged"), [(c, 1_000)], content: Mac.content("SYNTHETIC-STAGED"), epoch: 2)
        let counter = try XCTUnwrap(b.keptHead(c.admission)).counter
        let final = try await c.signedHead(counter + 1, listing: [version.listing]), sealed = try await c.sealed(final)
        insert(try await c.sealed(version, epoch: 2))
        try await c.leave(naming: final)
        for _ in 0..<2 { for mac in [a, b] { try await mac.sync() } }
        for mac in [a, b] {
            XCTAssertEqual(try mac.stagedItems.count, 1, mac.name)
            let held = try await held(by: mac)
            XCTAssertEqual(held, [2], mac.name)
        }
        insert(sealed)
        try await b.coordinator.refresh()
        let held = try await held(by: b), newest = try await b.pass.chain.state.newestEpoch
        XCTAssertEqual(newest, 3)
        XCTAssertEqual(held, [2, 3])
        try await settle([a, b], Self.shown + ["SYNTHETIC-STAGED = synthetic-value, ask"])
        for mac in [a, b] { try await assertHolds([3], mac) }
    }

    /// A version that only a newer App reads stays staged, and its epoch in use.
    func testAVersionInANewerFormatKeepsItsEpoch() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("newer")
        let newer = try b.version(id, [(b, 100)], content: Data("synthetic".utf8), contentFormat: 2)
        insert(try await b.sealed(newer))
        try await settle(macs, [])
        try await rotate(by: a)
        try await settle(macs, [])
        for mac in macs { try await assertHolds([1, 2], mac) }
        insert(try await b.sealed(newer, epoch: 2))
        try await settle(macs, [])
        for mac in macs { try await assertHolds([2], mac) }
    }

    /// While a change or a version of this Mac's waits, it retires nothing, whatever epoch that is under. The others do.
    func testAChangeThatWaitsKeepsEveryEpochHere() async throws {
        for isSent in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            a.leavesOutOwnSaves = true
            try a.create(Self.one)
            try await settle(macs)
            try await rotate(by: b)
            for mac in macs { mac.clock.advance(by: 60) }
            for mac in [b, a] { try await mac.sync() }
            try a.create("SYNTHETIC-TWO")
            if isSent {
                a.transport.failNext(.send, with: .timedOut, after: 1)
                _ = try await a.coordinator.sendBatch()
            }
            for _ in 0..<2 { for mac in macs { try await mac.coordinator.refresh() } }
            try await assertHolds([1, 2], a, "sent: \(isSent)")
            try await assertHolds([2], b, "sent: \(isSent)")
            a.clock.advance(by: 300)
            try await settle(macs, Self.shown + ["SYNTHETIC-TWO = synthetic-value, ask"])
            for mac in macs { try await assertHolds([2], mac, "sent: \(isSent)") }
        }
    }

    // MARK: A record under it

    /// The server returns a record of the first epoch. Nobody can tell what it holds, so it is set aside, and nothing is
    /// written over it for hours. Once the person has ignored it, one Mac saves the version that every Mac has.
    func testARecordUnderARetiredEpochWaitsForThePerson() async throws {
        let macs = try await library("A", "B"), a = macs[0], id = try a.create(Self.one)
        try await settle(macs)
        let older = try record(.item(id)), digest = try await onServer(id, for: a)?.digest
        try await rotate(by: a)
        try await settle(macs, Self.shown)
        let logs = [try await a.logged(), try await macs[1].logged()]
        for mac in macs { try await assertHolds([2], mac) }
        insert(older)
        for _ in 0..<3 {
            try await settle(macs, Self.shown)
            for mac in macs { mac.clock.advance(by: 3_600) }
        }
        XCTAssertEqual(logs.map(\.items), [[], []])
        for mac in macs { XCTAssertEqual(try mac.setAside, [older.name], mac.name) }
        XCTAssertEqual(try a.vault.ignoreSyncSetAsideRecords(using: .allow), [older.name])
        try await settle(macs, Self.shown)
        XCTAssertEqual(try record(.item(id)).epoch, 2)
        let after = try await onServer(id, for: a)?.digest
        XCTAssertEqual(after, digest)
        for mac in macs { XCTAssertEqual(try mac.setAside, [], mac.name) }
    }

    /// A head that the server returns under the first epoch says nothing, and freezes nobody. Its member writes over it once
    /// the person has ignored it.
    func testAHeadUnderARetiredEpochFreezesNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        try a.create(Self.one)
        try await settle(macs)
        let older = try record(.head(b.member.headID))
        XCTAssertEqual(older.epoch, 1)
        try await rotate(by: a)
        try await settle(macs, Self.shown)
        try await assertHolds([2], a)
        insert(older)
        try await a.sync()
        let isFrozen = await a.coordinator.isFrozen
        XCTAssertFalse(isFrozen)
        XCTAssertEqual(try a.setAside, [older.name])
        try await assertHolds([2], a)
        try b.change(Self.one, to: "synthetic-second")
        for mac in macs { mac.clock.advance(by: 300) }
        try await settle(macs, ["\(Self.one) = synthetic-second, ask"])
        for mac in macs { XCTAssertEqual(try mac.setAside, [older.name], mac.name) }
        XCTAssertEqual(try b.vault.ignoreSyncSetAsideRecords(using: .allow), [older.name])
        try await settle(macs, ["\(Self.one) = synthetic-second, ask"])
        XCTAssertEqual(try record(.head(b.member.headID)).epoch, 2)
        for mac in macs { XCTAssertEqual(try mac.setAside, [], mac.name) }
    }
}
