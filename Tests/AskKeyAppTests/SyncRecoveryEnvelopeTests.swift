import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The recovery envelopes in the zone (credential-sync spec → Recovery key, rotation and restore): every member keeps the
/// bytes of the current one and puts it back, and the replaced ones are deleted. Forks, freezes and damaged rows are in
/// `SyncRecoveryEnvelopeTests+Rows.swift`. Synthetic values only.
final class SyncRecoveryEnvelopeTests: SyncRecoveryTestCase {
    static let one = "SYNTHETIC-ONE"

    /// Macs that have fetched the key that A set, and what each sends from here on. A key that is not shown was set by a flow
    /// that had ended before the answer.
    func subject(_ names: String..., isShown: Bool = true) async throws -> (macs: [Mac], logs: [SyncSendLog], set: SyncStatement) {
        let macs = names.count == 2 ? try await library(names[0], names[1]) : try await library(names[0], names[1], names[2])
        let person = person(macs[0])
        if isShown {
            try await person.carryOut(person.creation)
        } else {
            let flow = try person.begin(person.creation)
            macs[0].transport.failNext(.send, with: .timedOut, after: 1)
            await person.proceed(flow)
            flow.end()
        }
        try await assertRecovery(macs)
        var logs = [SyncSendLog]()
        for mac in macs { logs.append(try await mac.logged()) }
        try await assertSame(macs)
        for log in logs { log.clear() }
        return (macs, logs, try await macs[0].pass.chain.tip)
    }

    func deletions(_ log: SyncSendLog) -> [[SyncRecordName]] { log.batches.map(\.deletions).filter { !$0.isEmpty } }
    /// Those saved again, not with their statement.
    func saves(_ log: SyncSendLog) -> [SyncRecordName] {
        log.batches.filter { !$0.atomic }.flatMap(\.saves).map(\.name).filter { if case .recoveryEnvelope = $0 { true } else { false } }
    }

    func name(_ statement: SyncStatement) throws -> SyncRecordName { .recoveryEnvelope(try XCTUnwrap(statement.recoveryEnvelope)) }
    func isInCloud(_ mac: Mac) async throws -> Bool? { try await mac.status.recoveryKey?.isInCloud }

    /// The record with a body that is not its envelope.
    func damaged(_ record: SyncFetchedRecord, _ body: Data = Data(count: 64)) -> SyncFetchedRecord {
        var record = record
        record.body = body
        return record
    }

    // MARK: Keeping it

    /// Also a member that only fetches keeps it from then on, and puts it back when CloudKit loses it.
    func testEveryMemberKeepsTheCurrentOne() async throws {
        let macs = try await library("A", "B"), (a, b) = (macs[0], macs[1])
        try await person(a).carryOut(person(a).creation)
        let set = try await a.pass.chain.tip, whole = try envelope(of: set)
        XCTAssertEqual(try a.keptEnvelope, whole.body)
        XCTAssertNil(try b.keptEnvelope)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.keptEnvelope, whole.body)
        XCTAssertEqual(try b.stagedEnvelopes, [])
        var isThere = try await isInCloud(b)
        XCTAssertEqual(isThere, true)

        let log = try await b.logged()
        server.deleteRecord(named: whole.name, in: Mac.libraryID)
        try await b.coordinator.refresh()
        isThere = try await isInCloud(b)
        XCTAssertEqual(isThere, false)
        try await b.send()
        XCTAssertEqual(saves(log), [try name(set)])
        XCTAssertEqual(try envelope(of: set).body, whole.body)
        isThere = try await isInCloud(b)
        XCTAssertEqual(isThere, true)
        try await assertRecovery(macs)

        // The next one takes its place, also on the Mac that has not issued it.
        let rotate = try await a.rotate()
        XCTAssertEqual(try a.keptEnvelope, try envelope(of: rotate).body)
        try await assertRecovery(macs)
        XCTAssertEqual(try b.keptEnvelope, try envelope(of: rotate).body)
    }

    /// Another Mac joins, and has the envelope from its first fetch.
    func testAMacThatJoinsKeepsIt() async throws {
        let (macs, _, set) = try await subject("A", "B"), c = try mac("C")
        try await macs[1].add(c)
        try await c.join(addedBy: macs[1])
        XCTAssertEqual(try c.keptEnvelope, try envelope(of: set).body)
        try await assertRecovery(macs + [c])
    }

    // MARK: Deleting the others

    /// They go first of all there is to send, in a batch of their own, and are no change that waits. Once one is gone, nobody
    /// asks again, unless it comes back.
    func testAReplacedOneIsDeletedOnce() async throws {
        let (macs, logs, set) = try await subject("A", "B"), a = macs[0], old = try name(set), whole = try envelope(of: set)
        try a.create(Self.one, permission: .allowed)
        try await assertRecovery(macs)
        try await macs[1].rotate()
        try a.set(Self.one, .hidden)
        logs[0].clear()
        try await a.coordinator.refresh()
        XCTAssertEqual(try a.vault.syncOutboundStatus(writer: a.identity.deviceID).waiting.count, 1, "the Hide alone")
        try await a.send()
        let first = try XCTUnwrap(logs[0].batches.first)
        XCTAssertEqual(first.deletions, [old])
        XCTAssertEqual(first.saves, [])
        XCTAssertFalse(first.atomic)
        XCTAssertEqual(logs[0].batches.dropFirst().first?.saves.map(\.name), [try name(a, Self.one)])
        try await assertRecovery(macs)
        try await a.relaunch()
        try await assertRecovery(macs)
        XCTAssertEqual(logs.map(deletions), [[[old]], []])

        // Whatever it holds by then.
        var newer = whole
        newer.formatVersion = 2
        for (count, copy) in [whole, damaged(whole), newer].enumerated() {
            insert(copy)
            try await assertRecovery(macs, "copy \(count)")
            XCTAssertEqual(logs.map(deletions), [Array(repeating: [old], count: count + 2), []])
            XCTAssertEqual(try a.setAside, [])
        }
    }

    /// CloudKit does not have the current one, or has something else under its name. Nobody deletes the other until it is
    /// back, whichever Mac puts it there.
    func testNothingIsDeletedBeforeTheCurrentOneIsInCloud() async throws {
        for isDamaged in [false, true] {
            try await startOver()
            let (macs, logs, set) = try await subject("A", "B"), (a, b) = (macs[0], macs[1]), rotate = try await b.rotate()
            let whole = try envelope(of: rotate), old = try name(set)
            if isDamaged { insert(damaged(whole)) } else { server.deleteRecord(named: whole.name, in: Mac.libraryID) }
            for _ in 0..<2 { try await a.sync() }
            var isThere = try await isInCloud(a)
            XCTAssertEqual(isThere, false)
            XCTAssertNil(try a.keptEnvelope, "the old one is of no use")
            XCTAssertEqual(deletions(logs[0]), [])
            XCTAssertTrue(envelopes.contains(old.text))
            if isDamaged {
                try await b.sync()
                XCTAssertEqual(deletions(logs[1]), [])
                try b.vault.ignoreSyncSetAsideRecords(using: .accepted)
            }
            try await b.sync()
            XCTAssertEqual(saves(logs[1]), [try name(rotate)])
            XCTAssertEqual(deletions(logs[1]), [[old]])
            try await assertRecovery(macs)
            isThere = try await isInCloud(a)
            XCTAssertEqual(isThere, true)
            XCTAssertEqual(try a.setAside, [])
            XCTAssertEqual(deletions(logs[0]), [])
        }
    }

    /// Several replaced ones go in one batch, and after a removal of the key the last one goes too.
    func testAllOfThemGoWithTheKey() async throws {
        let (macs, logs, set) = try await subject("A", "B"), b = macs[1]
        let rotates = [try await b.rotate(), try await b.rotate()], a = person(macs[0])
        try await macs[0].coordinator.refresh()
        try await a.carryOut(a.removal)
        logs[0].clear()
        try await macs[0].send()
        XCTAssertEqual(deletions(logs[0]), [try ([set] + rotates).map(name)])
        try await assertRecovery(macs)
        XCTAssertEqual(envelopes, [])
    }

    /// A deletion that fails rests until the next fetch, and one whose answer was lost is made once more unless the fetch
    /// says that the record is gone.
    func testADeletionThatFailsRests() async throws {
        for (isDone, omitsOwn) in [(false, false), (true, false), (true, true)] {
            try await startOver()
            let (macs, logs, set) = try await subject("A", "B"), a = macs[0], old = try name(set), what = "done \(isDone), omits \(omitsOwn)"
            a.leavesOutOwnSaves = omitsOwn
            try await macs[1].rotate()
            try await a.coordinator.refresh()
            a.transport.failNext(.send, with: isDone ? .timedOut : .other, after: isDone ? 1 : 0)
            for _ in 0..<2 { try await a.send() }
            XCTAssertEqual(deletions(logs[0]), [[old]], what)
            XCTAssertEqual(envelopes.contains(old.text), !isDone, what)
            try await a.sync()
            XCTAssertEqual(deletions(logs[0]).count, isDone && !omitsOwn ? 1 : 2, what)
            try await assertRecovery(macs, what)
            XCTAssertEqual(deletions(logs[1]), [], what)
        }
    }

    /// It was missing already, and noted for repair, when another one took its place. Nobody has said that it is gone for good,
    /// so it is deleted like any other, once.
    func testAMissingOneThatIsReplacedIsDeletedOnce() async throws {
        let (macs, logs, set) = try await subject("A", "B"), a = macs[0]
        server.deleteRecord(named: try name(set).text, in: Mac.libraryID)
        try await a.coordinator.refresh()
        var count = try await a.status.repairCount
        XCTAssertEqual(count, 1)
        try await macs[1].rotate()
        try await a.sync()
        count = try await a.status.repairCount
        XCTAssertEqual(count, 0)
        try await assertRecovery(macs)
        let old = try name(set)
        XCTAssertEqual(logs.map(deletions), [[[old]], [[old]]])
        XCTAssertEqual(logs.map(saves), [[], []])
    }

    /// This Mac has saved it again, and the answer was lost. Its own fetches leave it out, so the old note stays, and says
    /// nothing about what is in CloudKit now.
    func testAReplacedOneThatWasRepairedWithoutAnAnswerIsDeleted() async throws {
        let (macs, logs, set) = try await subject("A", "B"), a = macs[0], old = try name(set)
        a.leavesOutOwnSaves = true
        server.deleteRecord(named: old.text, in: Mac.libraryID)
        a.transport.failNext(.send, with: .timedOut, after: 1)
        try await a.sync()
        XCTAssertEqual(saves(logs[0]), [old])
        XCTAssertEqual(envelopes, [old.text])
        try await macs[1].rotate()
        try await a.sync()
        XCTAssertEqual(deletions(logs[0]), [[old]])
        try await assertRecovery(macs)
    }

    /// The answer to the statement that issued it was lost, and by the next try CloudKit has lost the envelope alone.
    func testOneThatIsLostBeforeItsStatementSettles() async throws {
        let macs = try await library("A", "B"), a = macs[0], person = person(a), flow = try person.begin(person.creation)
        a.transport.failNext(.send, with: .timedOut, after: 1)
        await person.proceed(flow)
        // No fetch says so, only the read by name before the next try.
        server.withhold(from: a.name) { $0.hasPrefix("r_") }
        server.deleteRecord(named: try XCTUnwrap(envelopes.first), in: Mac.libraryID)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing)
        let isThere = try await isInCloud(a), count = try await a.status.repairCount
        XCTAssertEqual(isThere, false)
        XCTAssertEqual(count, 1)
        server.release(to: a.name)
        await person.confirm(flow)
        try await assertRecovery(macs)
        XCTAssertEqual(envelopes.count, 1)
    }

    /// It was set aside when another one took its place: there is nothing to decide about it any more.
    func testADamagedOneThatIsReplacedGoes() async throws {
        let (macs, logs, set) = try await subject("A", "B"), whole = try envelope(of: set)
        insert(damaged(whole))
        for mac in macs {
            try await mac.sync()
            XCTAssertEqual(try mac.setAside, [whole.name], mac.name)
        }
        try await macs[1].rotate()
        try await assertRecovery(macs)
        for mac in macs { XCTAssertEqual(try mac.setAside, [], mac.name) }
        XCTAssertEqual(logs.map(saves), [[], []])
    }

    // MARK: What is under its name

    /// Something else is under the current one's name: noise, or the envelope of another statement. It is set aside, and
    /// replaced only once the person ignores it. A Mac that never had the bytes says so too.
    func testADamagedCurrentOneWaitsForAnIgnore() async throws {
        for isOfAnother in [false, true] {
            try await startOver()
            let (macs, _, set) = try await subject("A", "B"), (a, b) = (macs[0], macs[1])
            let earlier = try XCTUnwrap(envelope(of: set).body), rotate = try await a.rotate(), whole = try envelope(of: rotate)
            insert(damaged(whole, isOfAnother ? earlier : Data(count: 64)))
            let logs = [try await a.logged(), try await b.logged()]
            for _ in 0..<2 { for mac in macs { try await mac.sync() } }
            for mac in macs {
                let isThere = try await isInCloud(mac)
                XCTAssertEqual(isThere, false, mac.name)
                XCTAssertEqual(try mac.setAside, [whole.name], mac.name)
            }
            XCTAssertEqual(try a.keptEnvelope, whole.body)
            XCTAssertNil(try b.keptEnvelope)
            XCTAssertEqual(logs.map(saves), [[], []])
            XCTAssertEqual(logs.map(deletions), [[], []])
            // B has nothing to put there.
            for mac in [b, a] {
                try mac.vault.ignoreSyncSetAsideRecords(using: .accepted)
                try await mac.sync()
            }
            XCTAssertEqual(logs.map(saves), [[try name(rotate)], []])
            XCTAssertEqual(try envelope(of: rotate).body, whole.body)
            try await assertRecovery(macs)
            for mac in macs { XCTAssertEqual(try mac.setAside, []) }
        }
    }

    /// Nobody ever names it. It waits until this Mac knows the whole chain, then goes without a word, and holds nothing back.
    func testOneThatNothingNames() async throws {
        let (macs, logs, _) = try await subject("A", "B"), a = macs[0]
        let stray = SyncFetchedRecord(type: .member, name: SyncRecordName.recoveryEnvelope(Mac.digest("stray")).text, formatVersion: 1,
                                      epoch: 0, body: Data(count: 64), systemFields: Data())
        insert(stray)
        insert(try await macs[1].item(Mac.id("item"), [(macs[1], 1)], Self.one))
        a.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await a.coordinator.refresh() }
        XCTAssertEqual(try a.stagedEnvelopes, [stray.name])
        XCTAssertEqual(try a.credentials.count, 1)
        try await a.coordinator.refresh()
        XCTAssertEqual(try a.stagedEnvelopes, [])
        XCTAssertEqual(try a.setAside, [])
        let isApplied = await a.coordinator.isApplied
        XCTAssertTrue(isApplied)
        try await assertRecovery(macs)
        XCTAssertTrue(envelopes.contains(stray.name))
        XCTAssertEqual(logs.map(deletions), [[], []])
    }

    /// The fetch breaks off between the envelope and the statement that names it.
    func testOneThatArrivesBeforeItsStatement() async throws {
        let macs = try await library("A", "B"), b = macs[1]
        try await person(macs[0]).carryOut(person(macs[0]).creation)
        let whole = try envelope(of: try await macs[0].pass.chain.tip)
        server.withhold(from: b.name) { !$0.hasPrefix("r_") }
        b.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        XCTAssertEqual(try b.stagedEnvelopes, [whole.name])
        XCTAssertNil(try b.keptEnvelope)
        server.release(to: b.name)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedEnvelopes, [])
        XCTAssertEqual(try b.keptEnvelope, whole.body)
        try await assertRecovery(macs)
    }
}
