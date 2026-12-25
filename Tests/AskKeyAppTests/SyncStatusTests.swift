import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the coordinator says about sync, and the versions that a head lists and that are not here (credential-sync spec →
/// Heads; Mac App and copy). Synthetic values only.
final class SyncStatusTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    private func missing(_ mac: Mac) async throws -> Set<SyncDigest> { try await mac.coordinator.status.missingChanges }

    // MARK: Missing versions

    /// Ten minutes after the applied fetch that first missed it, a listed version is reported. A later head that lists it
    /// too starts no new wait, and its arrival ends the notice.
    func testAMissingVersionIsReportedAfterTenMinutes() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], admission = try a.admission
        let version = try a.version(Mac.id("item"), [(a, 1)], content: Mac.content("SYNTHETIC-ONE"))
        insert(try await a.head(2, listing: [version.listing]))
        try await b.coordinator.refresh()
        b.clock.advance(by: 300)
        insert(try await a.head(3, listing: [version.listing]))
        try await b.coordinator.refresh()
        b.clock.advance(by: 299)
        var reported = try await missing(b)
        XCTAssertEqual(reported, [])
        b.clock.advance(by: 1)
        reported = try await missing(b)
        XCTAssertEqual(reported, [admission])
        XCTAssertEqual(try b.credentials, [])

        // Another version that is missed now waits for its own ten minutes.
        insert(try await a.sealed(version))
        let next = try a.version(Mac.id("item"), [(a, 4)], content: Mac.content("SYNTHETIC-ONE", "synthetic-second"))
        try await b.coordinator.refresh()
        insert(try await a.head(5, listing: [next.listing]))
        for wait in [600, 0] as [TimeInterval] {
            try await b.coordinator.refresh()
            reported = try await missing(b)
            XCTAssertEqual(reported, wait == 0 ? [admission] : [])
            b.clock.advance(by: wait)
        }
    }

    /// The first fetch of a run that is applied starts the wait. After that a fetch that fails, or one that runs, leaves
    /// the notice as it is, but nothing is said while a record that was fetched is not processed.
    func testMissingVersionsAreJudgedOverProcessedFetches() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], admission = try a.admission
        let versions = try ["first", "second"].map { try a.version(Mac.id($0), [(a, 1)], content: Mac.content("SYNTHETIC-\($0)")) }
        insert(try await a.head(2, listing: versions.map(\.listing).sorted { $0.itemID < $1.itemID }))
        func assertReported(_ expected: Set<SyncDigest>, _ message: String, line: UInt = #line) async throws {
            let reported = try await missing(b)
            XCTAssertEqual(reported, expected, message, line: line)
        }
        func failToFetch(after pages: Int) async throws {
            b.transport.failNext(.fetch, with: .other, after: pages)
            await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        }
        try await failToFetch(after: 1)
        b.clock.advance(by: 600)
        try await assertReported([], "no fetch is applied yet")
        try await b.coordinator.refresh()
        b.clock.advance(by: 600)
        try await assertReported([admission], "applied")
        try await failToFetch(after: 0)
        try await assertReported([admission], "a fetch that brought nothing")

        // A record that fails, over a fetch that runs and then ends early.
        try b.fail(Mac.id("bad"))
        insert(try await a.item(Mac.id("bad"), [(a, 2)], "SYNTHETIC-bad"))
        let coordinator = b.coordinator!, hold = b.transport.holdNext(.fetch)
        b.transport.failNext(.fetch, with: .other, after: 1)
        let fetch = Task { try await coordinator.refresh() }
        await hold.reached()
        try await assertReported([admission], "a fetch runs")
        await hold.release()
        _ = await fetch.result
        try await assertReported([], "a record is not processed")
        for _ in 0..<2 { try await b.coordinator.refresh() }
        try await assertReported([admission], "it is kept by rule")

        // An arrival counts, whatever becomes of the fetch that brought it.
        for (index, version) in versions.enumerated() {
            insert(try await a.sealed(version))
            try await failToFetch(after: 1)
            try await assertReported(index == 0 ? [admission] : [], "after version \(index)")
        }
        try await b.relaunch()
        try await assertReported([], "after a relaunch")
    }

    /// This Mac's own head, and one of a Mac that left, make nothing missing.
    func testOnlyOtherMembersMissAnything() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        func listing(_ mac: Mac) throws -> [SyncHead.Version] {
            [try mac.version(Mac.id("item"), [(mac, 1)], content: Mac.content("SYNTHETIC-ONE")).listing]
        }
        for mac in [b, c] { insert(try await mac.head(2, listing: listing(mac))) }
        try await b.coordinator.refresh()
        b.clock.advance(by: 600)
        var reported = try await missing(b)
        XCTAssertEqual(reported, [try c.admission])
        try await a.remove(c.admission)
        try await b.coordinator.refresh()
        reported = try await missing(b)
        XCTAssertEqual(reported, [])
    }

    /// What counts as here: a version that is applied or covered by the applied one, and one that waits by rule or for the
    /// person. A record that fails is not here, nor is one that was set aside.
    func testWhatCountsAsHere() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try a.admission
        func version(_ name: String, _ counter: UInt64, _ credential: String? = nil, _ value: String = "synthetic-value",
                     kind: SyncItemKind = .credential, origin: SyncID? = nil) throws -> SyncItemVersion {
            try a.version(Mac.id(name), [(a, counter)], kind: kind, origin: origin, content: Mac.content(credential ?? "SYNTHETIC-\(name)", value))
        }
        let applied = try version("applied", 1), newer = try version("newer", 2), older = try version("older", 1)
        let conflict = try version("conflict", 2, nil, "synthetic-remote"), collision = try version("z collision", 1, "SYNTHETIC-applied")
        let branch = try version("branch", 3, kind: .branch, origin: Mac.id("nowhere"))
        let failing = try version("failing", 1), unread = try version("unread", 1), damaged = try version("damaged", 1)
        // Its original is here in a row that does not open, so nobody can tell whether that one covers it.
        let side = try version("x side", 1, kind: .branch, origin: damaged.itemID)
        let damagedNext = try version("struck", 2), withdrawn = try c.version(Mac.id("withdrawn"), [(c, 1)], content: Mac.content("SYNTHETIC-C"))
        let first: [SyncItemVersion] = [applied, newer, older, try version("conflict", 1), damaged, try version("struck", 1), withdrawn]
        for version in first { insert(try await a.sealed(version)) }
        try await b.coordinator.refresh()
        try b.edit(conflict.itemID, "SYNTHETIC-conflict", "synthetic-local")
        for item in [damaged, damagedNext] { _ = try b.damage(item.itemID) }
        try b.fail(failing.itemID)
        for version in [conflict, collision, branch, failing, damagedNext] { insert(try await a.sealed(version)) }
        var closed = try await a.sealed(unread)
        closed.body = Data(count: 64)
        insert(closed)
        try await a.remove(c.admission)

        let absent = try version("absent", 1), twin = try version("applied", 1, nil, "synthetic-twin")
        let listed: [SyncItemVersion] = [applied, try version("newer", 1), try version("older", 2), conflict, collision, branch, failing, unread,
                                         damaged, damagedNext, withdrawn, absent, side]
        insert(try await a.head(9, listing: listed.map(\.listing).sorted { $0.itemID < $1.itemID },
                                branches: [.init(originID: damaged.itemID, branchID: side.itemID)]))
        for _ in 0..<3 { try await b.coordinator.refresh() }
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        let expected: Set<SyncID> = [older.itemID, failing.itemID, unread.itemID, damagedNext.itemID, absent.itemID]
        XCTAssertEqual(try b.vault.syncMissingItems(listedBy: [admission]), [admission: expected])

        insert(try await a.head(10, listing: [twin.listing]))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncMissingItems(listedBy: [admission]), [admission: [applied.itemID]], "the same vector, another version")
        XCTAssertEqual(try b.vault.syncMissingItems(listedBy: [c.admission]), [:], "no head")
    }

    // MARK: The other values

    func testTheAccountIsTheLibrarysOwnOrAnotherOrUnverified() async throws {
        let b = try await library("A", "B")[1]
        var account = try await b.coordinator.status.account
        XCTAssertEqual(account, .bound)
        b.openGate(account: "synthetic-other")
        account = try await b.coordinator.status.account
        XCTAssertEqual(account, .other)
        b.vault.deviceAccess.invalidateAccount()
        account = try await b.coordinator.status.account
        XCTAssertEqual(account, .unverified)
    }

    /// Why the last fetch failed stays until one succeeds, also of a read that is part of an append.
    func testTheLastFetchsFailureStaysUntilOneSucceeds() async throws {
        let b = try await library("A", "B")[1]
        let failures: [SyncTransportError] = [.zoneMissing, .notResponding, .networkUnavailable, .accountUnavailable,
                                              .rateLimited(retryAfter: 7), .timedOut]
        for expected in failures {
            b.transport.failNext(.fetch, with: expected)
            await assertThrows(expected) { try await b.coordinator.refresh() }
            var failure = try await b.coordinator.status.fetchFailure
            XCTAssertEqual(failure, expected)
            b.clock.advance(by: SyncTransportWait.standard)
            try await b.coordinator.refresh()
            failure = try await b.coordinator.status.fetchFailure
            XCTAssertNil(failure)
        }
        b.transport.failNext(.fetch, with: .zoneMissing)
        await assertThrows(SyncTransportError.zoneMissing) { try await b.rotate() }
        let failure = try await b.coordinator.status.fetchFailure
        XCTAssertEqual(failure, .zoneMissing)
    }

    func testTheQuotaIsReportedUntilASaveSucceeds() async throws {
        let b = try await library("A", "B")[1]
        b.transport.failNext(.send, with: .quotaExceeded)
        await assertThrows(SyncTransportError.quotaExceeded) { try await b.rotate() }
        for _ in 0..<2 {
            let isOverQuota = try await b.coordinator.status.isOverQuota
            XCTAssertTrue(isOverQuota)
            try await b.coordinator.refresh()
        }
        let finished = try await b.coordinator.finishAppend()
        XCTAssertNotNil(finished)
        let isOverQuota = try await b.coordinator.status.isOverQuota
        XCTAssertFalse(isOverQuota)
    }

    /// The date is that of the last applied fetch, not of one that ended early or left a record behind. It is stored, and
    /// a new binding starts without one.
    func testTheLastSyncIsWhenAFetchWasLastApplied() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], start = b.clock.now(), bad = Mac.id("bad")
        func assertLastSync(_ expected: Date?, _ message: String, line: UInt = #line) async throws {
            let date = try await b.coordinator.status.lastSync
            XCTAssertEqual(date, expected, message, line: line)
        }
        try await assertLastSync(start, "joined")
        b.clock.advance(by: 60)
        b.transport.failNext(.fetch, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        try await assertLastSync(start, "an incomplete fetch")
        try b.fail(bad)
        insert(try await a.item(bad, [(a, 1)], "SYNTHETIC-BAD"))
        try await b.coordinator.refresh()
        try await assertLastSync(start, "a record failed")
        try b.repair(bad)
        try await b.coordinator.refresh()
        try await assertLastSync(start + 60, "applied")
        b.clock.advance(by: 60)
        try await b.relaunch()
        try await assertLastSync(start + 60, "after a relaunch")

        try await b.leave()
        try b.begin()
        try await assertLastSync(nil, "another binding")
    }

    /// Each kind of record that waits or was refused is counted once, and what ends it takes it out again.
    func testRecordsThatWaitOrWereRefusedAreCounted() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        var status = try await b.coordinator.status
        XCTAssertEqual([status.newerFormatCount, status.setAsideCount, status.undecidedCount, status.failedOfferCount], [0, 0, 0, 0])
        XCTAssertEqual(status.failing, [])
        XCTAssertFalse(status.needsNewerVersion || status.isCounterMarkRefused || status.isStorageFailing || status.isSlow)

        var newer = try await a.item(Mac.id("newer"), [(a, 1)], "SYNTHETIC-NEWER"), closed = try await a.item(Mac.id("closed"), [(a, 1)], "SYNTHETIC-CLOSED")
        let good = closed, newest = try await a.item(Mac.id("newer"), [(a, 2)], "SYNTHETIC-NEWER")
        (newer.formatVersion, closed.body) = (2, Data(count: 64))
        var beyond = try await a.item(Mac.id("beyond"), [(a, 1)], "SYNTHETIC-BEYOND")
        beyond.epoch = 9
        let content = try a.version(Mac.id("content"), [(a, 1)], content: Data("{}".utf8), contentFormat: 2), failing = Mac.id("failing")
        try b.fail(failing)
        for record in [newer, closed, beyond, try await a.sealed(content), try await a.item(failing, [(a, 1)], "SYNTHETIC-FAILING")] {
            insert(record)
        }
        for count in 1...4 {
            try await b.coordinator.refresh()
            status = try await b.coordinator.status
            XCTAssertEqual([status.newerFormatCount, status.setAsideCount, status.undecidedCount], [2, 2, 0], "pass \(count)")
            XCTAssertEqual(status.failing, count >= 3 ? [SyncRecordName.item(failing).text] : [], "pass \(count)")
        }
        let coordinator = b.coordinator!, hold = b.transport.holdNext(.fetch), before = status
        let fetch = Task { try await coordinator.refresh() }
        await hold.reached()
        status = try await b.coordinator.status
        XCTAssertEqual(status, before, "a fetch that runs changes nothing")
        await hold.release()
        try await fetch.value

        _ = try b.vault.ignoreSyncSetAsideRecords(using: .accepted)
        status = try await b.coordinator.status
        XCTAssertEqual(status.setAsideCount, 0, "ignored")
        // Nothing says any more that the person ignored it.
        try b.write(#"UPDATE "sync_set_aside" SET "sealed" = x'00'"#)
        status = try await b.coordinator.status
        XCTAssertEqual(status.setAsideCount, 2, "damaged")

        try b.repair(failing)
        beyond.epoch = 1
        for record in [good, newest, beyond] { insert(record) }
        try await b.coordinator.refresh()
        status = try await b.coordinator.status
        XCTAssertEqual([status.newerFormatCount, status.setAsideCount, status.undecidedCount], [1, 0, 0])
        XCTAssertEqual(status.failing, [])
    }

    func testWhatStopsThisMacIsReported() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        // A Keychain mark that does not open.
        let mark = b.library.keys.deviceItems[.syncWriterMark]
        b.library.keys.deviceItems[.syncWriterMark] = Data([0])
        try await b.coordinator.refresh()
        var status = try await b.coordinator.status
        XCTAssertTrue(status.isCounterMarkRefused)
        b.library.keys.deviceItems[.syncWriterMark] = mark
        // A storage that takes no write once the items come.
        let stop = SyncCommitObserver(allowing: try await b.commitsBeforeItems())
        status = try await b.coordinator.status
        XCTAssertFalse(status.isCounterMarkRefused)
        try stage([try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE")], on: b)
        try b.observe(stop)
        await assertThrows(SyncCommitObserver.Refused()) { try await b.coordinator.refresh() }
        status = try await b.coordinator.status
        XCTAssertTrue(status.isStorageFailing)
        XCTAssertNil(status.fetchFailure)
        try b.stopObserving(stop)
        // A gate that closes meanwhile is no storage that fails.
        let access = b.vault.deviceAccess, before = stop.count
        let closing = SyncCommitObserver { if $0 == before + 1 { access.invalidateAccount() } }
        try b.observe(closing)
        await assertThrows(SyncTransportError.stalePermit) { try await b.coordinator.refresh() }
        status = try await b.coordinator.status
        XCTAssertFalse(status.isStorageFailing)
        try b.stopObserving(closing)
        b.openGate()
        // A statement that only an update reads.
        var newer = try record(try await a.rotate().recordName)
        newer.formatVersion = 2
        insert(newer)
        try await b.coordinator.refresh()
        status = try await b.coordinator.status
        XCTAssertTrue(status.needsNewerVersion)
    }
}
