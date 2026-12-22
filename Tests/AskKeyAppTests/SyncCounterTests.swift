import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The one source of a Mac's counters (credential-sync spec → Sending → Counters): none before a complete fetch, above
/// everything it can know of, and never the same one twice. Synthetic values only.
final class SyncCounterTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    private func next(_ mac: Mac) async throws -> UInt64 { try await mac.coordinator.counters.next() }
    private func open(_ mac: Mac) -> SyncCounterSource {
        let counters = SyncCounterSource(vault: mac.vault, device: mac.identity.deviceID)
        counters.open()
        return counters
    }

    func testNoCounterBeforeACompleteFetchOfThisProcess() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let first = try await next(b)
        XCTAssertEqual(first, 1)
        try await b.relaunch()
        await assertThrows(SyncCounterError.noCompleteFetch) { try await next(b) }
        insert(try await a.item(Mac.id("item"), [(a, 1), (b, 5_000)], "SYNTHETIC-ONE"))
        b.transport.failNext(.fetch, with: .networkUnavailable, after: 1)
        await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
        await assertThrows(SyncCounterError.noCompleteFetch) { try await next(b) }
        // A storage that fails leaves entries unread, however complete the fetch was.
        insert(try await a.item(Mac.id("second"), [(a, 1), (b, 6_000)], "SYNTHETIC-TWO"))
        try b.write("""
            CREATE TRIGGER "synthetic" BEFORE DELETE ON "sync_inbound" WHEN OLD."record_name" LIKE 'i%'
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
        do {
            try await b.coordinator.refresh()
            XCTFail("the rows cannot go")
        } catch {}
        await assertThrows(SyncCounterError.noCompleteFetch) { try await next(b) }
        try b.write(#"DROP TRIGGER "synthetic""#)
        try await b.coordinator.refresh()
        let after = try await next(b)
        XCTAssertEqual(after, 6_001)
    }

    /// This Mac's entry counts wherever it was fetched, whatever becomes of the record, and keeps counting once the row
    /// is gone.
    func testEveryFetchedEntryIsAFloor() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], own = b.identity.deviceID
        func assertFloor(_ entry: UInt64, _ record: SyncFetchedRecord, _ message: String, line: UInt = #line) async throws {
            insert(record)
            try await b.coordinator.refresh()
            // As when its row was processed long ago.
            try b.write(#"DELETE FROM "sync_inbound""#)
            try await b.relaunch()
            try await b.coordinator.refresh()
            let counter = try await next(b)
            XCTAssertEqual(counter, entry + 1, message, line: line)
        }
        try await assertFloor(10_000, try await a.item(Mac.id("item"), [(a, 1), (b, 10_000)], "SYNTHETIC-ONE"), "applied")
        let branch = try a.version(Mac.id("branch"), [(a, 1), (b, 20_000)], kind: .branch, origin: Mac.id("nowhere"),
                                   content: Mac.content("SYNTHETIC-TWO"))
        try await assertFloor(20_000, try await a.sealed(branch), "kept staged")
        let unknown = try SyncItemVersion.make(
            kind: .credential, libraryID: Mac.libraryID, itemID: Mac.id("unknown"), originID: nil, writerAdmission: Mac.digest("nobody"),
            firstEpoch: 1, writtenAt: a.clock.now(), vector: SyncVersionVector([a.identity.deviceID: 1, own: 30_000]), resolves: [],
            contentFormat: 1, content: Mac.content("SYNTHETIC-THREE"), identity: a.identity)
        try await assertFloor(30_000, try await a.sealed(unknown), "set aside")
        let listed = try SyncHead.Version(itemID: Mac.id("item"), vector: SyncVersionVector([own: 40_000]), digest: Mac.digest("version"))
        try await assertFloor(40_000, try await Self.head(of: a, listing: [listed]), "a head's list")
        try await assertFloor(50_000, try await Self.head(of: b, counter: 50_000), "this Mac's own head")
        try await a.remove(c.admission)
        let held = try await c.item(Mac.id("held"), [(b, 60_000), (c, 1)], "SYNTHETIC-HELD")
        try await assertFloor(60_000, held, "held")
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [Mac.id("held")])
    }

    private static func head(of mac: Mac, counter: UInt64 = 1,
                             listing versions: [SyncHead.Version] = []) async throws -> SyncFetchedRecord {
        let pass = try await mac.pass
        let head = try SyncHead.make(libraryID: Mac.libraryID, headID: mac.member.headID, memberAdmission: mac.admission, counter: counter,
                                     epoch: 1, chainPosition: pass.chain.state.position, chainDigest: pass.chain.tip.digest,
                                     writtenAt: mac.clock.now(), versions: versions, branches: [], identity: mac.identity)
        let key = try XCTUnwrap(pass.keyring.epochKeys[1])
        return SyncFetchedRecord(type: .head, name: SyncRecordName.head(head.headID).text, formatVersion: 1, epoch: 1,
                                 body: try head.sealed(contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Mac.libraryID, epoch: 1)),
                                 systemFields: Data())
    }

    /// The Keychain mark counts when the database is an old copy, and the database copy when the Keychain has none.
    func testBothMarksAreFloors() async throws {
        let b = try await library("A", "B")[1], device = b.identity.deviceID
        try b.vault.saveSyncWriterMark(SyncWriterMark(deviceID: device, mark: 700))
        var counter = try open(b).next()
        XCTAssertEqual(counter, 701)
        b.library.keys.deviceItems[.syncWriterMark] = nil
        counter = try open(b).next()
        XCTAssertEqual(counter, 701 + 1_024)
        try b.write(#"DELETE FROM "sync_state" WHERE "key" = 'counter'"#)
        counter = try open(b).next()
        XCTAssertEqual(counter, 701 + 2 * 1_024)
    }

    /// The mark is above a counter before anyone has it, in the Keychain first, and one write reserves 1,024.
    func testTheMarkIsAboveEveryCounterInUse() async throws {
        let b = try await library("A", "B")[1], keys = b.library.keys, counters = open(b)
        var writes = 0
        keys.afterDeviceSave = { if $0 == .syncWriterMark { writes += 1 } }
        for expected in 1...UInt64(1_024) {
            XCTAssertEqual(try counters.next(), expected)
            if expected == 1 {
                XCTAssertEqual(try b.vault.syncWriterMark(), SyncWriterMark(deviceID: b.identity.deviceID, mark: 1_024))
                XCTAssertEqual(try b.vault.syncCounters().mark, 1_024)
            }
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try counters.next(), 1_025)
        XCTAssertEqual(try b.vault.syncWriterMark()?.mark, 2_048)
        XCTAssertEqual(writes, 2)

        // An entry above the counters in use but below the mark, as after a restored database, takes no new mark.
        try b.vault.store.writeSyncTables { try $0.raiseCounters(seen: 1_500) }
        XCTAssertEqual(try counters.next(), 1_501)
        try b.vault.store.writeSyncTables { try $0.raiseCounters(seen: 9_000) }
        XCTAssertEqual(try counters.next(), 9_001)
        XCTAssertEqual(try b.vault.syncWriterMark()?.mark, 9_001 + 1_023)
        keys.afterDeviceSave = nil
    }

    /// Without the mark there is no counter. One reserved in the Keychain alone is spent.
    func testAMarkThatCannotBeWrittenGivesNoCounter() async throws {
        struct Failure: Error {}
        let b = try await library("A", "B")[1], keys = b.library.keys, counters = open(b)
        keys.deviceSaveFailure = Failure()
        await assertThrows(Failure()) { try counters.next() }
        keys.deviceSaveFailure = nil
        XCTAssertEqual(try b.vault.syncCounters().mark, 0)
        let refusing = SyncCommitObserver(allowing: 0)
        try b.observe(refusing)
        await assertThrows(SyncCommitObserver.Refused()) { try counters.next() }
        try b.stopObserving(refusing)
        XCTAssertEqual(try b.vault.syncWriterMark()?.mark, 1_024)
        XCTAssertEqual(try counters.next(), 1_025)
    }

    /// Callers at the same time, and several sources over one library, each of which reserves its own counters first, as
    /// when a coordinator replaces another.
    func testNoCounterIsGivenOutTwice() async throws {
        let b = try await library("A", "B")[1]
        var given = [UInt64]()
        let rounds: [(sources: Int, calls: Int)] = [(2, 1_500)] + Array(repeating: (8, 1), count: 60)
        for (sources, calls) in rounds {
            let sources = (0..<sources).map { _ in open(b) }
            given += try await withThrowingTaskGroup(of: [UInt64].self) { group in
                for caller in 0..<8 {
                    let source = sources[caller % sources.count]
                    group.addTask { try (0..<calls).map { _ in try source.next() } }
                }
                return try await group.reduce(into: [UInt64]()) { $0 += $1 }
            }
        }
        XCTAssertEqual(given.count, 8 * 1_560)
        XCTAssertEqual(Set(given).count, given.count)
    }

    /// Another device's mark, as before an identity reset that was cut short, is a floor and then replaced. One that does
    /// not open gives no counter, and nothing overwrites it.
    func testAForeignMarkIsAFloorAndAnUnreadableOneStops() async throws {
        let b = try await library("A", "B")[1], other = try XCTUnwrap(DeviceID(rawValue: Data(repeating: 5, count: 16)))
        try b.vault.saveSyncWriterMark(SyncWriterMark(deviceID: other, mark: 5_000))
        XCTAssertEqual(try open(b).next(), 5_001)
        XCTAssertEqual(try b.vault.syncWriterMark(), SyncWriterMark(deviceID: b.identity.deviceID, mark: 6_024))

        let damaged = Data(repeating: 1, count: 40)
        b.library.keys.deviceItems[.syncWriterMark] = damaged
        for _ in 0..<2 { await assertThrows(SyncStorageError.keychainValueRefused) { try open(b).next() } }
        XCTAssertEqual(b.library.keys.deviceItems[.syncWriterMark], damaged)
    }

    /// An entry no Mac could have counted to does not use the counters up. This Mac writes nothing over that item, and
    /// goes on with the others.
    func testAnAbsurdEntryEndsNoCounters() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], hostile = Mac.id("hostile"), other = Mac.id("other")
        insert(try await a.item(hostile, [(a, 1), (b, .max)], "SYNTHETIC-ONE"))
        insert(try await a.item(other, [(a, 1), (b, 3)], "SYNTHETIC-TWO"))
        try await b.coordinator.refresh()
        try b.edit(hostile, "SYNTHETIC-ONE", "synthetic-local")
        try b.edit(other, "SYNTHETIC-TWO", "synthetic-local")
        let context = try await b.buildContext
        XCTAssertThrowsError(try b.vault.buildSyncVersions(context)) { XCTAssertEqual($0 as? SyncBuildError, .staleCounter) }
        let built = try b.vault.syncBuiltVersions().map { try $0.version() }
        XCTAssertEqual(built.map(\.itemID), [other])
        XCTAssertLessThan(try XCTUnwrap(built.first).vector.counter(for: b.identity.deviceID), 10)
    }
}
