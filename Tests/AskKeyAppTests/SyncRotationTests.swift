import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The Rotate that the members left append after a Leave (credential-sync spec → Membership statements → Pending Leaves,
/// Departed entries). Two to four Macs with real libraries over one in-memory server. What the builder derives is in
/// `SyncRotationTests+Builder.swift`, stops and damaged rows in `SyncRotationTests+Stops.swift`. Synthetic values only.
final class SyncRotationTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// The Rotates on the chain that `mac` follows.
    func rotates(on mac: Mac) async throws -> [SyncStatement] { try await mac.pass.chain.path.filter { $0.kind == .rotate } }

    func assertRotates(_ count: Int, on mac: Mac, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws {
        let rotates = try await rotates(on: mac)
        XCTAssertEqual(rotates.count, count, message, file: file, line: line)
    }

    /// The only Rotate lists `leaves` and `versions`, and `mac` may build and send again.
    func assertRotate(_ leaves: [SyncStatement], listing versions: [SyncItemVersion], on mac: Mac, _ message: String = "",
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let rotates = try await rotates(on: mac), allows = try await mac.pass.allowsBuilding
        XCTAssertEqual(rotates.count, 1, message, file: file, line: line)
        XCTAssertTrue(allows, message, file: file, line: line)
        guard case .rotate(let listed, let epoch, let departed, .keep)? = rotates.first?.body else {
            return XCTFail("no Rotate that keeps the recovery key", file: file, line: line)
        }
        XCTAssertEqual(listed, leaves.map(\.digest).sorted(), message, file: file, line: line)
        XCTAssertEqual(epoch, 2, message, file: file, line: line)
        XCTAssertEqual(departed.count, versions.count, message, file: file, line: line)
        XCTAssertEqual(Set(departed), Set(versions.map(Self.departed)), message, file: file, line: line)
    }

    nonisolated static func departed(_ version: SyncItemVersion) -> SyncStatement.DepartedVersion {
        .init(writerAdmission: version.writerAdmission, itemID: version.itemID, versionDigest: version.digest)
    }

    func exposed(on mac: Mac) throws -> [String] { try mac.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name).sorted() }

    // MARK: What it lists

    /// The Leave names no head, as one of an erase that had no time for it. What this Mac applied is listed and stays, and
    /// what comes later is held.
    func testALeaveThatNamesNoHeadNeedsNoWait() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let applied = try c.version(Mac.id("applied"), [(c, 1)], content: Mac.content("SYNTHETIC-APPLIED"))
        let late = try c.version(Mac.id("late"), [(c, 2)], content: Mac.content("SYNTHETIC-LATE"))
        insert(try await c.sealed(applied))
        try await b.coordinator.refresh()
        insert(try await c.sealed(late))
        let leave = try await c.leave()
        for mac in [b, a, b] {
            try await mac.coordinator.refresh()
            try await assertRotate([leave], listing: [applied], on: mac, mac.name)
            XCTAssertEqual(try mac.credentials, ["SYNTHETIC-APPLIED = synthetic-value, ask"], mac.name)
            XCTAssertEqual(try mac.vault.syncHolds().map(\.itemID), [late.itemID], mac.name)
            XCTAssertEqual(try mac.stagedItems, [], mac.name)
            XCTAssertEqual(try exposed(on: mac), ["SYNTHETIC-APPLIED", "SYNTHETIC-LATE"], mac.name)
        }
        let tip = try await b.pass.chain.tip
        XCTAssertEqual(tip.envelopes.map(\.recipient), [try a.admission, try b.admission].sorted())
        await assertThrows(SyncTransportError.stalePermit) { try await c.coordinator.refresh() }
    }

    /// The final head names a version that applies, a side of a conflict, one whose name is taken and one that only an
    /// update reads. The Rotate lists all four, so they count on a Mac that joins once the head's epoch is retired, and what
    /// the head left out is held on every Mac.
    func testTheRotateListsWhatTheFinalHeadNames() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], d = try mac("D")
        insert(try await a.item(Mac.id("taken"), [(a, 1)], "SYNTHETIC-TAKEN"))
        insert(try await a.item(Mac.id("edit"), [(a, 2)], "SYNTHETIC-EDIT", "synthetic-a"))
        for mac in [a, b] { try await mac.coordinator.refresh() }
        let applied = try c.version(Mac.id("applied"), [(c, 1)], content: Mac.content("SYNTHETIC-APPLIED"))
        let side = try c.version(Mac.id("edit"), [(a, 1), (c, 2)], content: Mac.content("SYNTHETIC-EDIT", "synthetic-c"))
        let colliding = try c.version(Mac.id("colliding"), [(c, 3)], content: Mac.content("SYNTHETIC-TAKEN", "synthetic-c"))
        let newer = try c.version(Mac.id("newer"), [(c, 4)], content: Data("synthetic".utf8), contentFormat: 2)
        let unlisted = try c.version(Mac.id("unlisted"), [(c, 5)], content: Mac.content("SYNTHETIC-UNLISTED"))
        let named = [applied, side, colliding, newer], versions = named + [unlisted]
        for version in versions { insert(try await c.sealed(version)) }
        let final = try await c.signedHead(listing: named.sorted { $0.itemID < $1.itemID }.map(\.listing))
        insert(try await c.sealed(final))
        let leave = try await c.leave(naming: final)
        for mac in [b, a] {
            try await mac.coordinator.refresh()
            try await assertRotate([leave], listing: named, on: mac, mac.name)
            XCTAssertEqual(try mac.vault.syncConflicts().map(\.itemID), [side.itemID], mac.name)
            XCTAssertEqual(try mac.vault.syncCollisions().map(\.itemID), [colliding.itemID], mac.name)
            XCTAssertEqual(try mac.vault.syncHolds().map(\.itemID), [unlisted.itemID], mac.name)
            XCTAssertEqual(try mac.credentials, ["SYNTHETIC-APPLIED = synthetic-value, ask", "SYNTHETIC-EDIT = synthetic-a, ask",
                                                 "SYNTHETIC-TAKEN = synthetic-value, ask"], mac.name)
        }

        // Each record is wrapped under the new epoch by then, and nobody wraps a departed member's head.
        for version in versions { insert(try await a.sealed(version, epoch: 2)) }
        insert(try await a.item(Mac.id("taken"), [(a, 1)], "SYNTHETIC-TAKEN", epoch: 2))
        try await a.add(d, holding: [2])
        try await d.join(addedBy: a)
        XCTAssertNil(try d.keptHead(final.memberAdmission))
        XCTAssertEqual(try d.vault.syncCollisions().count, 1)
        XCTAssertEqual(try d.vault.syncHolds().map(\.itemID), [unlisted.itemID])
        XCTAssertEqual(try d.vault.syncStoredStatus().newerContentCount, 1)
        XCTAssertEqual(try d.credentials.filter { !$0.contains("TAKEN") },
                       ["SYNTHETIC-APPLIED = synthetic-value, ask", "SYNTHETIC-EDIT = synthetic-c, ask"])
    }

    /// Two Leaves in a row, the second of which waits: one Rotate lists both and what each of the two wrote.
    func testTwoLeavesEndWithOneRotate() async throws {
        let macs = try await library("A", "B", "C", "D"), b = macs[1], c = macs[2], d = macs[3]
        let ofC = try c.version(Mac.id("of c"), [(c, 1)], content: Mac.content("SYNTHETIC-C"))
        let ofD = try d.version(Mac.id("of d"), [(d, 1)], content: Mac.content("SYNTHETIC-D"))
        insert(try await c.sealed(ofC))
        try await b.coordinator.refresh()
        let final = try await d.signedHead(listing: [ofD.listing]), head = try await d.sealed(final), item = try await d.sealed(ofD)
        let first = try await c.leave(), second = try await d.leave(naming: final)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            try await assertRotates(0, on: b)
        }
        insert(head)
        try await b.coordinator.refresh()
        try await assertRotates(0, on: b, "the head is here, and the version that it names is not")
        insert(item)
        try await b.coordinator.refresh()
        try await assertRotate([first, second], listing: [ofC, ofD], on: b)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-C = synthetic-value, ask", "SYNTHETIC-D = synthetic-value, ask"])
        XCTAssertEqual(try exposed(on: b), ["SYNTHETIC-C", "SYNTHETIC-C", "SYNTHETIC-D", "SYNTHETIC-D"], "each of the two could read both")
    }

    /// Once a Leave is rotated, a later one gets a Rotate of its own. It lists nothing of the first leaver's again, and does
    /// not wait for what never came from there. What only an earlier head of a leaver listed is nothing to miss.
    func testALaterLeaveGetsARotateOfItsOwn() async throws {
        let macs = try await library("A", "B", "C", "D"), b = macs[1], versions = try macs[2...].enumerated().map { index, mac in
            try mac.version(Mac.id("item \(index)"), [(mac, 1)], content: Mac.content("SYNTHETIC-\(index)"))
        }
        for (mac, version) in zip(macs[2...], versions) { insert(try await mac.sealed(version)) }
        let gone = try macs[2].version(Mac.id("gone"), [(macs[2], 2)], content: Mac.content("SYNTHETIC-GONE"))
        insert(try await macs[2].head(listing: [gone.listing]))
        try await b.coordinator.refresh()
        for (index, mac) in macs[2...].enumerated() {
            let absent = index == 0 ? try await mac.signedHead() : nil, leave = try await mac.leave(naming: absent)
            try await b.coordinator.refresh()
            if absent != nil {
                b.clock.advance(by: 600)
                try await b.coordinator.refresh()
            }
            let tip = try await b.pass.chain.tip
            XCTAssertEqual(tip.body, .rotate(leaves: [leave.digest], newEpoch: UInt32(index) + 2, departed: [Self.departed(versions[index])],
                                             recoveryKey: .keep))
            let named = try await b.coordinator.status.missingChanges
            XCTAssertEqual(named, [])
            try await b.relaunch()
        }
        XCTAssertEqual(try b.credentials.count, 2)
    }

    // MARK: The wait

    /// One of the versions never arrives. Ten minutes after the first applied fetch that missed it the Rotate goes without
    /// it and the status names the leaver, whether or not the App ran on; a new run waits anew. The version still counts
    /// where it arrives later, by the final head.
    func testTheRotateWaitsTenMinutesForAVersion() async throws {
        for relaunches in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), b = macs[1], c = macs[2], admission = try c.admission
            let here = try c.version(Mac.id("here"), [(c, 1)], content: Mac.content("SYNTHETIC-HERE"))
            let absent = try c.version(Mac.id("z absent"), [(c, 2)], content: Mac.content("SYNTHETIC-ABSENT"))
            let final = try await c.signedHead(listing: [here.listing, absent.listing]), late = try await c.sealed(absent)
            insert(try await c.sealed(here))
            insert(try await c.sealed(final))
            let leave = try await c.leave(naming: final)
            // A fetch that is not applied starts no wait.
            b.transport.failNext(.fetch, with: .networkUnavailable, after: 1)
            await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
            b.clock.advance(by: 600)
            for seconds in [0, 300, 299] {
                b.clock.advance(by: TimeInterval(seconds))
                try await b.coordinator.refresh()
                try await assertRotates(0, on: b, "after \(seconds)")
                let named = try await b.coordinator.status.missingChanges
                XCTAssertEqual(named, [])
            }
            if relaunches {
                try await b.relaunch()
                b.clock.advance(by: 1)
                try await b.coordinator.refresh()
                try await assertRotates(0, on: b, "the wait starts again")
                b.clock.advance(by: 599)
                try await b.coordinator.refresh()
                try await assertRotates(0, on: b, "the wait starts again")
            }
            b.clock.advance(by: 1)
            try await b.coordinator.refresh()
            try await assertRotate([leave], listing: [here], on: b)
            var named = try await b.coordinator.status.missingChanges
            XCTAssertEqual(named, [admission])
            insert(late)
            try await b.coordinator.refresh()
            named = try await b.coordinator.status.missingChanges
            XCTAssertEqual(named, [])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ABSENT = synthetic-value, ask", "SYNTHETIC-HERE = synthetic-value, ask"])
            try await assertRotates(1, on: b)
        }
    }

    /// The final head itself never arrives. What applied before the Leave is listed; what waited for the head is held, and
    /// stays so when the head comes after all.
    func testTheRotateWaitsTenMinutesForAFinalHead() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], c = macs[2]
        let before = try c.version(Mac.id("before"), [(c, 1)], content: Mac.content("SYNTHETIC-BEFORE"))
        let after = try c.version(Mac.id("after"), [(c, 2)], content: Mac.content("SYNTHETIC-AFTER"))
        insert(try await c.sealed(before))
        // An earlier head is no answer for the one that the Leave names.
        insert(try await c.head(listing: [before.listing]))
        try await b.coordinator.refresh()
        let final = try await c.signedHead(listing: [after.listing, before.listing]), late = try await c.sealed(final)
        insert(try await c.sealed(after))
        let leave = try await c.leave(naming: final)
        for seconds in [0, 599] {
            b.clock.advance(by: TimeInterval(seconds))
            try await b.coordinator.refresh()
            try await assertRotates(0, on: b, "after \(seconds)")
            XCTAssertEqual(try b.stagedItems.count, 1)
        }
        b.clock.advance(by: 1)
        try await b.coordinator.refresh()
        try await assertRotate([leave], listing: [before], on: b)
        for _ in 0..<2 {
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-BEFORE = synthetic-value, ask"])
            XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [after.itemID])
            insert(late)
            try await b.coordinator.refresh()
        }
    }

    /// A version that has arrived and does not apply is not processed, though it needs no fetch any more; one whose record
    /// was set aside is, since nothing is left to come.
    func testAVersionThatFailsHoldsTheRotateBackAndOneSetAsideDoesNot() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], c = macs[2]
        let failing = try c.version(Mac.id("failing"), [(c, 1)], content: Mac.content("SYNTHETIC-FAILING"))
        let refused = try c.version(Mac.id("refused"), [(c, 2)], content: Mac.content("SYNTHETIC-REFUSED"))
        let final = try await c.signedHead(listing: [failing.listing, refused.listing].sorted { $0.itemID < $1.itemID })
        insert(try await c.sealed(final))
        insert(try await c.sealed(failing))
        var bad = try await c.sealed(refused)
        bad.body = Data(count: 64)
        insert(bad)
        let leave = try await c.leave(naming: final)
        try b.fail(failing.itemID)
        try await b.coordinator.refresh()
        b.clock.advance(by: 600)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            try await assertRotates(0, on: b, "no fetch was applied")
        }
        XCTAssertEqual(try b.setAside, [bad.name])
        try b.repair(failing.itemID)
        try await b.coordinator.refresh()
        try await assertRotate([leave], listing: [failing], on: b)
    }

    /// A Leave that needs no wait still needs an applied fetch, since what is listed comes from the library.
    func testTheRotateNeedsAnAppliedFetch() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        let leave = try await c.leave()
        try b.fail(Mac.id("item"))
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            try await assertRotates(0, on: b)
        }
        try b.repair(Mac.id("item"))
        try await b.coordinator.refresh()
        try await assertRotate([leave], listing: [], on: b)
    }

    /// The Rotate's own read brings another Leave, which waits for its final head. Nothing is signed for the first alone.
    func testALeaveThatComesWithTheAppendHasItsOwnWait() async throws {
        let macs = try await library("A", "B", "C", "D"), b = macs[1], c = macs[2], d = macs[3], server = server, reads = SyncReadCount()
        let final = try await d.signedHead()
        let first = try await c.leave(), second = try await d.leave(naming: final)
        // The tip is as old as the chain is for B, so that it sees nothing amiss.
        let name = second.recordName.text
        server.withhold(from: "B") { $0 == name }
        try await b.relaunch { base in
            SyncObservedReads(base: base, starting: { _ in if reads.next() == 2 { server.release(to: "B") } })
        }
        try await b.coordinator.refresh()
        XCTAssertEqual(reads.count, 2, "an append had begun")
        try await assertRotates(0, on: b)
        XCTAssertNil(try b.stored)
        b.clock.advance(by: 599)
        try await b.coordinator.refresh()
        try await assertRotates(0, on: b)
        b.clock.advance(by: 1)
        try await b.coordinator.refresh()
        try await assertRotate([first, second], listing: [], on: b)
    }

    // MARK: What holds it back

    /// A Rotate that is due waits while a member's head speaks against this chain, also when that head's row no longer
    /// opens, and while this Mac lacks an epoch's key. It goes in the fetch that ends the reason.
    func testTheRotateWaitsWhileThisMacIsFrozenOrLacksAKey() async throws {
        for reason in ["head", "damaged head", "envelope"] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            var whole: SyncFetchedRecord?
            if reason == "envelope" {
                var bare = try record(try await a.rotate().recordName)
                (whole, bare.envelopes) = (bare, nil)
                try await c.coordinator.refresh()
                insert(bare)
            } else {
                insert(try await a.head(at: 1, digest: Mac.digest("other")))
            }
            try await b.coordinator.refresh()
            if reason == "damaged head" { try b.damageHead(a.admission) }
            let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE"))
            let final = try await c.signedHead(listing: [version.listing], epoch: 1)
            insert(try await c.sealed(version))
            insert(try await c.sealed(final))
            let leave = try await c.leave(naming: final), statements = statementCount
            for seconds in [0, 600] {
                b.clock.advance(by: TimeInterval(seconds))
                try await b.coordinator.refresh()
                XCTAssertEqual(statementCount, statements, "\(reason) after \(seconds)")
            }
            if let whole { insert(whole) } else { insert(try await a.head()) }
            try await b.coordinator.refresh()
            XCTAssertEqual(statementCount, statements + 1, reason)
            let tip = try await b.pass.chain.tip
            XCTAssertEqual(tip.body, .rotate(leaves: [leave.digest], newEpoch: whole == nil ? 2 : 3, departed: [Self.departed(version)],
                                             recoveryKey: .keep), reason)
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"], reason)
        }
    }

    /// A member that writes heads nobody can follow freezes the others for good, and a Leave comes in between. The person
    /// can still remove that Mac: the Rotate that has to go first is theirs to ask for too.
    func testAFrozenMacRotatesAndRemovesWhenAsked() async throws {
        let macs = try await library("A", "B", "C", "D"), a = macs[0], b = macs[1], c = macs[2], d = macs[3], target = try d.admission
        insert(try await d.head(at: 1, digest: Mac.digest("other")))
        try await c.leave()
        try await b.coordinator.refresh()
        try await assertRotates(0, on: b)
        let vault = b.vault
        func remove() async throws -> SyncStatement {
            try await b.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
        }
        await assertThrows(SyncChainViolation.leavePending) { try await remove() }
        try await b.coordinator.append { try $0.draft(for: .rotate, in: vault) }
        let removed = try await remove()
        XCTAssertEqual(removed.body.newEpoch, 3)
        try await b.coordinator.refresh()
        let isFrozen = await b.coordinator.isFrozen, state = try await b.pass.chain.state
        XCTAssertFalse(isFrozen)
        XCTAssertEqual(Set(state.members.map(\.digest)), [try a.admission, try b.admission])
    }

    // MARK: Two members at once

    /// A and B rotate for the same Leave at the same moment. The tip lets one in; the other finds that nothing is left to
    /// do, and both hold the same chain, keys and library.
    func testTwoMembersThatRotateAtOnce() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE"))
        insert(try await c.sealed(version))
        for mac in [a, b] { try await mac.coordinator.refresh() }
        let leave = try await c.leave(), hold = a.transport.holdNext(.send, at: .request)
        let task = Task { try await a.coordinator.refresh() }
        await hold.reached()
        try await b.coordinator.refresh()
        await hold.release()
        try await task.value
        var states: [[String]] = []
        for mac in [a, b] {
            try await assertRotate([leave], listing: [version], on: mac, mac.name)
            XCTAssertNil(try mac.stored, mac.name)
            let tip = try await mac.pass.chain.tip, signer = try b.admission
            XCTAssertEqual(tip.signer, signer, mac.name)
            states.append(try await mac.state)
        }
        XCTAssertEqual(states[0], states[1])
        let keys = try await a.pass.keyring.epochKeys, others = try await b.pass.keyring.epochKeys
        XCTAssertEqual(keys, others)
    }

    /// The statements on the server.
    var statementCount: Int { server.records(in: Mac.libraryID).count { $0.name.hasPrefix("s_") } }
}

/// Counts reads, from any thread.
final class SyncReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    var count: Int { lock.withLock { made } }
    func next() -> Int {
        lock.withLock {
            made += 1
            return made
        }
    }
}
