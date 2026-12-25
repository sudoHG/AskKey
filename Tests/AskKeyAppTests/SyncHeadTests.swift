import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The members' heads are verified, kept in `sync_heads` and used for the items (credential-sync spec → Heads; Receiving,
/// step 3), and this Mac's own is built. Two or more Macs with real libraries over one in-memory server. Synthetic
/// values only.
final class SyncHeadTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    // MARK: Which head counts

    /// Whatever the budget, the newest copy of each member's head is kept and no row stays. One that is not newer than the
    /// last one read says nothing, after a relaunch too.
    func testTheLastHeadOfEachMemberIsKeptAndNoRowStays() async throws {
        for budget in [1, SyncStagedRow.budget] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            b.budget = budget
            try await b.relaunch()
            let item = try a.version(Mac.id("item"), [(a, 1)], content: Mac.content("SYNTHETIC-ONE"))
            let first = try await a.signedHead(3), last = try await a.signedHead(4, listing: [item.listing])
            let twin = try await a.signedHead(4), other = try await c.signedHead(9)
            let copies: [SyncFetchedRecord] = [try await a.sealed(first), try await c.sealed(other), try await a.sealed(last),
                                               try await a.sealed(first), try await a.sealed(twin)]
            try stage(copies, on: b)
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                XCTAssertEqual(try b.keptHead(a.admission), last, "budget \(budget)")
                XCTAssertEqual(try b.keptHead(c.admission), other, "budget \(budget)")
                XCTAssertEqual(try b.stagedHeads, [])
                XCTAssertEqual(try b.setAside, [])
                let isApplied = await b.coordinator.isApplied
                XCTAssertTrue(isApplied)
                try await b.relaunch()
                insert(copies[0])
            }
        }
    }

    /// The chain step commits what a head claims about the chain before the head pass reads its lists. When the storage or
    /// the gate ends the pass between the two, the claim is ahead of the last head read, and is no floor for that one.
    func testTheCounterOfTheChainClaimIsNoFloor() async throws {
        for closesGate in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], admission = try a.admission
            let first = try await a.signedHead(1), second = try await a.signedHead(2)
            insert(try await a.sealed(first))
            try await b.coordinator.refresh()
            let last = try await b.commitsBeforeItems() + 1, access = b.vault.deviceAccess
            let stop = SyncCommitObserver(allowing: closesGate ? .max : last) { if closesGate, $0 == last { access.invalidateAccount() } }
            insert(try await a.sealed(second))
            try b.observe(stop)
            do {
                try await b.coordinator.refresh()
                XCTFail("nothing stopped it")
            } catch {}
            try b.stopObserving(stop)
            let binding = try XCTUnwrap(b.vault.syncBinding()?.id)
            XCTAssertEqual(stop.count, last)
            XCTAssertEqual(try b.vault.syncChainRows(binding: binding).heads[admission]?.claim?.counter, 2)
            XCTAssertEqual(try b.keptHead(admission), first, "the chain step keeps what the head pass stored")

            b.reopenGate()
            try await b.relaunch()
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.keptHead(admission), second)
            XCTAssertEqual(try b.vault.syncChainRows(binding: binding).heads[admission]?.claim?.counter, 2, "and the other way round")
        }
    }

    /// The gate closes once the first of two batches has committed: the second head is not kept, and its row stays.
    func testAGateThatClosesBetweenTwoHeadsKeepsTheSecondStaged() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], others = [macs[0], macs[2]]
        b.budget = 1
        try await b.relaunch()
        for mac in others { insert(try await mac.head(3)) }
        try await b.coordinator.refresh()
        // The page, then the first head.
        let last = try await b.commitsBeforeItems() + 2, access = b.vault.deviceAccess
        let closing = SyncCommitObserver { if $0 == last { access.invalidateAccount() } }
        for mac in others { insert(try await mac.head(4)) }
        try b.observe(closing)
        await assertThrows(SyncTransportError.stalePermit) { try await b.coordinator.refresh() }
        try b.stopObserving(closing)
        XCTAssertEqual(try others.compactMap { try b.keptHead($0.admission)?.counter }.sorted(), [3, 4])
        XCTAssertEqual(try b.stagedHeads.count, 1)
        b.openGate()
        try await b.coordinator.refresh()
        XCTAssertEqual(try others.compactMap { try b.keptHead($0.admission)?.counter }, [4, 4])
        XCTAssertEqual(try b.stagedHeads, [])
    }

    /// Each record in turn is set aside and changes nothing that was read before; a good head, also the last one again,
    /// ends that.
    func testAHeadThatBreaksARuleIsSetAside() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try a.admission
        let good = try await a.signedHead(5), again = try await a.sealed(good)
        insert(again)
        try await b.coordinator.refresh()
        var bodiless = try await a.head(6), closed = try await a.head(6), unknown = try await a.head(6)
        (bodiless.body, closed.body) = (nil, Data(count: 64))
        unknown.name = SyncRecordName.head(Mac.id("stranger")).text
        let foreign = try SyncHead.make(libraryID: Mac.libraryID, headID: a.member.headID, memberAdmission: c.admission, counter: 7,
                                        epoch: 1, chainPosition: 1, chainDigest: Mac.digest("any"), writtenAt: a.clock.now(),
                                        versions: [], branches: [], identity: a.identity)
        let cases: [(String, SyncFetchedRecord)] = [
            ("no body", bodiless), ("does not open", closed), ("signed by another member", try await c.head(8, as: a)),
            ("speaks for another member", try await a.sealed(foreign)), ("an ID that nobody has", unknown)
        ]
        for (message, record) in cases {
            insert(record)
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.setAside, [record.name], message)
            XCTAssertEqual(try b.keptHead(admission), good, message)
            XCTAssertEqual(try b.stagedHeads, [], message)
            let isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied, message)
            try b.vault.clearSyncSetAside(recordNames: [unknown.name])
            insert(again)
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.setAside, [], message)
        }

        // A staged row that is damaged itself says nothing at all.
        try stage([try await a.head(9)], on: b)
        try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE "record_name" LIKE 'h%'"#)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.setAside, [again.name])
        XCTAssertEqual(try b.stagedHeads, [])
        XCTAssertEqual(try b.keptHead(admission), good)
    }

    /// A member signs a head for another record than its own. Whoever asks for that member's head gets none from there.
    func testAHeadInAnotherMembersRecordIsNotItsWriters() async throws {
        let macs = try await library("A", "C"), a = macs[0], c = macs[1], pass = try await a.pass
        let member = try XCTUnwrap(pass.chain.state.admission(a.admission))
        for (id, isRead) in [(a.member.headID, true), (c.member.headID, false)] {
            let head = try SyncHead.make(libraryID: Mac.libraryID, headID: id, memberAdmission: a.admission, counter: 7,
                                         epoch: 1, chainPosition: 1, chainDigest: Mac.digest("any"), writtenAt: a.clock.now(),
                                         versions: [], branches: [], identity: a.identity)
            switch try await a.sealed(head).head(of: member, on: pass.chain, epochKeys: pass.keyring.epochKeys) {
            case .head(let read): XCTAssertTrue(isRead && read == head)
            case .foreign: XCTAssertFalse(isRead)
            default: XCTFail("it opens")
            }
        }
    }

    /// While the chain may still explain a head that does not open, or an ID that nobody has, the row stays and is
    /// counted. The fetch is applied nevertheless.
    func testAHeadWaitsForAChainThatMayExplainIt() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], c = try mac("C")
        let rotation = try await a.rotate()
        server.withhold(from: "B") { $0 == rotation.recordName.text }
        try await a.add(c)
        try await c.join(addedBy: a)
        let heads = [try await a.signedHead(3), try await c.signedHead(3)]
        insert(try await a.sealed(heads[0]))
        insert(try await c.sealed(heads[1]))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedHeads.count, 2)
        XCTAssertEqual(try b.setAside, [])
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        var undecided = try await b.coordinator.status.undecidedCount
        XCTAssertEqual(undecided, 2)

        server.release(to: "B")
        try await b.coordinator.refresh()
        XCTAssertEqual(try [a, c].map { try b.keptHead($0.admission) }, heads)
        XCTAssertEqual(try b.stagedHeads, [])
        XCTAssertEqual(try b.setAside, [])
        undecided = try await b.coordinator.status.undecidedCount
        XCTAssertEqual(undecided, 0)
    }

    /// Only an update reads such a head, so its row stays until a later copy is read.
    func testAHeadInANewerFormatStays() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        var newer = try await a.head(3)
        newer.formatVersion = 2
        insert(newer)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedHeads, [newer.name])
        XCTAssertEqual(try b.setAside, [])
        XCTAssertNil(try b.keptHead(a.admission))
        let last = try await a.signedHead(4)
        insert(try await a.sealed(last))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedHeads, [])
        XCTAssertEqual(try b.keptHead(a.admission), last)
    }

    /// The server no longer has a head: what it said stays.
    func testADeletedHeadTakesNothingBack() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], head = try await a.signedHead(3)
        insert(try await a.sealed(head))
        try await b.coordinator.refresh()
        server.deleteRecord(named: SyncRecordName.head(head.headID).text, in: Mac.libraryID)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.keptHead(a.admission), head)
        XCTAssertEqual(try b.stagedHeads, [])
        XCTAssertEqual(try b.setAside, [])
    }

    // MARK: Final heads

    /// The versions of a leaver that its final head lists count, whether that head came before the Leave or with it; the
    /// others wait for the Rotate, which holds what it does not list. A head it writes after leaving counts for nothing.
    func testTheFinalHeadOfALeaverSaysWhatCounts() async throws {
        for cameBefore in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try c.admission
            let listed = try c.version(Mac.id("listed"), [(c, 1)], content: Mac.content("SYNTHETIC-LISTED"))
            let unlisted = try c.version(Mac.id("unlisted"), [(c, 2)], content: Mac.content("SYNTHETIC-UNLISTED"))
            // One that never arrives keeps the Leave pending.
            let absent = try c.version(Mac.id("z absent"), [(c, 9)], content: Mac.content("SYNTHETIC-ABSENT"))
            let final = try await c.signedHead(3, listing: [listed.listing, absent.listing])
            let later = try await c.head(4, listing: [listed.listing, unlisted.listing])
            // The same counter, and not what the Leave names.
            let twin = try await c.head(3, listing: [listed.listing, unlisted.listing])
            let sealed = try await c.sealed(final)
            if cameBefore {
                insert(sealed)
                try await b.coordinator.refresh()
            }
            try await c.leave(naming: final)
            for version in [listed, unlisted] { insert(try await c.sealed(version)) }
            try stage(cameBefore ? [twin, later] : [twin, sealed, later], on: b)
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                XCTAssertEqual(try b.keptHead(admission), final, "came before: \(cameBefore)")
                XCTAssertEqual(try b.credentials, ["SYNTHETIC-LISTED = synthetic-value, ask"])
                XCTAssertEqual(try b.stagedItems, [SyncRecordName.item(unlisted.itemID).text])
                XCTAssertEqual(try b.setAside, [])
                try await b.relaunch()
            }
            try await a.rotate()
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-LISTED = synthetic-value, ask"])
            XCTAssertEqual(try b.stagedItems, [])
            XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [unlisted.itemID])
        }
    }

    /// A version that waits for its leaver's final head applies in the pass that brings it.
    func testAVersionThatWaitsAppliesWithTheFinalHead() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], c = macs[2]
        let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE"))
        insert(try await c.head(2))
        try await b.coordinator.refresh()
        let final = try await c.signedHead(3, listing: [version.listing]), sealed = try await c.sealed(final)
        insert(try await c.sealed(version))
        try await c.leave(naming: final)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, [])
        XCTAssertEqual(try b.stagedItems.count, 1)
        insert(sealed)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
        XCTAssertEqual(try b.stagedItems, [])
    }

    /// Nobody wraps a departed member's head again. A Mac that joined after its epoch ended cannot open it, which is no
    /// sign of tampering.
    func testAFinalHeadUnderAnEndedEpochIsNotSetAside() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], d = try mac("D")
        let final = try await b.signedHead(3), sealed = try await b.sealed(final)
        try await b.leave(naming: final)
        try await a.coordinator.refresh()
        try await a.rotate()
        try await a.add(d, holding: [2])
        try await d.join(addedBy: a)
        insert(sealed)
        try await d.coordinator.refresh()
        XCTAssertEqual(try d.setAside, [])
        XCTAssertEqual(try d.stagedHeads, [])
        XCTAssertNil(try d.keptHead(final.memberAdmission))
        // One of a member under that epoch is.
        insert(try await a.head(5, epoch: 1))
        try await d.coordinator.refresh()
        XCTAssertEqual(try d.setAside, [SyncRecordName.head(a.member.headID).text])
    }

    /// While this Mac's envelope for the epoch is missing, its key may still come, for a head of a member that left too.
    func testAFinalHeadWaitsForAMissingEnvelope() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        var bare = try record(try await a.rotate().recordName)
        let whole = bare
        try await c.coordinator.refresh()
        bare.envelopes = nil
        insert(bare)
        let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE"), epoch: 2)
        let final = try await c.signedHead(3, listing: [version.listing]), sealed = try await c.sealed(final)
        XCTAssertEqual(final.epoch, 2)
        insert(sealed)
        insert(try await c.sealed(version, epoch: 2))
        try await c.leave(naming: final)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.stagedHeads, [sealed.name])
            XCTAssertEqual(try b.setAside, [])
            XCTAssertEqual(try b.credentials, [])
        }
        insert(whole)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.keptHead(final.memberAdmission), final)
        XCTAssertEqual(try b.stagedHeads, [])
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
    }

    // MARK: Branches

    /// A head that names another original for a branch than the branch has breaks a rule, whichever of the two came first.
    /// The same head is judged again when it comes again, and a branch that is not here says nothing.
    func testABranchPairThatNamesAnotherOriginalIsSetAside() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], admission = try a.admission
        let origin = Mac.id("a origin"), other = Mac.id("b other"), branch = Mac.id("c branch")
        let origins = try [origin, other].map { try a.version($0, [(a, 1)], content: Mac.content("SYNTHETIC-\($0)")) }
        let side = try a.version(branch, [(a, 2)], kind: .branch, origin: origin, content: Mac.content("SYNTHETIC-BRANCH"))
        let bad = try await a.head(3, listing: [side.listing], branches: [.init(originID: other, branchID: branch)])
        insert(bad)
        try await b.coordinator.refresh()
        XCTAssertNotNil(try b.keptHead(admission))
        XCTAssertEqual(try b.setAside, [])

        for version in origins + [side] { insert(try await a.sealed(version)) }
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertNil(try b.keptHead(admission))
            XCTAssertEqual(try b.setAside, [bad.name])
            insert(bad)
        }

        let good = try await a.signedHead(4, listing: [side.listing], branches: [.init(originID: origin, branchID: branch)])
        insert(try await a.sealed(good))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.keptHead(admission), good)
        XCTAssertEqual(try b.setAside, [])
        // An item that is no branch has no original.
        insert(try await a.head(5, listing: [origins[1].listing], branches: [.init(originID: origin, branchID: other)]))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.setAside, [bad.name])
    }

    /// A final head that contradicts a branch which is here already grants nothing, not even in the pass that reads it.
    func testAFinalHeadOverAWrongBranchPairGrantsNothing() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], origin = Mac.id("a origin")
        let side = try a.version(Mac.id("c branch"), [(a, 2)], kind: .branch, origin: origin, content: Mac.content("SYNTHETIC-BRANCH"))
        insert(try await a.item(origin, [(a, 1)], "SYNTHETIC-ORIGIN"))
        insert(try await a.sealed(side))
        try await b.coordinator.refresh()
        let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE")), before = try b.credentials
        let final = try await c.signedHead(3, listing: [side.listing, version.listing],
                                           branches: [.init(originID: Mac.id("b other"), branchID: side.itemID)])
        let sealed = try await c.sealed(final)
        insert(sealed)
        insert(try await c.sealed(version))
        try await c.leave(naming: final)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.setAside, [sealed.name])
            XCTAssertNil(try b.keptHead(final.memberAdmission))
            XCTAssertEqual(try b.stagedItems, [SyncRecordName.item(version.itemID).text])
            XCTAssertEqual(try b.credentials, before)
        }
    }

    // MARK: A damaged row

    /// A row of `sync_heads` that does not open concerns its member alone. The status names it, and the next head replaces
    /// it, whatever its counter: nothing says any more which one was read last.
    func testADamagedRowStopsOnlyItsMember() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try a.admission
        let kept = try await c.signedHead(3), next = try await a.signedHead(2)
        insert(try await a.head(5))
        insert(try await c.sealed(kept))
        try await b.coordinator.refresh()
        try b.damageHead(admission)
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            let isApplied = await b.coordinator.isApplied, named = try await b.coordinator.status.unreadableHeads
            XCTAssertTrue(isApplied)
            XCTAssertEqual(named, [admission])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
            XCTAssertEqual(try b.keptHead(c.admission), kept)
            try await b.relaunch()
        }
        insert(try await a.sealed(next))
        try await b.coordinator.refresh()
        let named = try await b.coordinator.status.unreadableHeads
        XCTAssertEqual(named, [])
        XCTAssertEqual(try b.keptHead(admission), next)
    }

    /// Without the final head, the leaver's versions wait for the Rotate and are held after it.
    func testADamagedFinalHeadIsOnlyStricter() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE"))
        let final = try await c.signedHead(3, listing: [version.listing]), item = try await c.sealed(version)
        insert(try await c.sealed(final))
        try await c.leave(naming: final)
        try await b.coordinator.refresh()
        try b.damageHead(final.memberAdmission)
        insert(item)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, [])
        XCTAssertEqual(try b.stagedItems, [item.name])
        try await a.rotate()
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [version.itemID])
    }

    // MARK: This Mac's own

    /// It lists what CloudKit has saved: tombstones and branches too, an unsent change only once its version is confirmed,
    /// and for a version withdrawn at a departure the one it replaced. Another Mac reads it as any other head.
    func testThisMacsHeadListsWhatCloudKitHasSaved() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        func version(_ mac: Mac, _ name: String, _ counters: [(Mac, UInt64)], kind: SyncItemKind = .credential, origin: String? = nil,
                     resolves: [SyncDigest] = [], isGone: Bool = false) throws -> SyncItemVersion {
            try mac.version(Mac.id(name), counters, kind: kind, origin: origin.map(Mac.id), resolves: resolves,
                            content: isGone ? nil : Mac.content("SYNTHETIC-\(origin ?? name)", "synthetic \(counters.count)"))
        }
        let edited = try version(a, "edited", [(a, 1)]), damaged = try version(a, "damaged", [(a, 1)])
        let origin = try version(a, "origin", [(a, 1)]), branch = try version(a, "branch", [(a, 2)], kind: .branch, origin: "origin")
        // A deletion that lost to an edit is an open branch; only a cleanup closes one.
        let deletion = try version(a, "deletion", [(a, 3)], kind: .branch, origin: "origin", isGone: true)
        let before = try version(a, "covered", [(a, 1)]), gone = try version(a, "gone", [(a, 2)], isGone: true)
        let covering = try version(c, "covered", [(a, 1), (c, 1)]), only = try version(c, "only", [(c, 2)])
        let side = try version(c, "settled", [(a, 1), (c, 3)]), resolved = try version(a, "side", [(a, 4)], kind: .branch, origin: "settled")
        let settled = try version(a, "settled", [(a, 5), (c, 3)], resolves: [side.digest, resolved.digest])
        let cut = try version(a, "tidied", [(a, 6)], kind: .branch, origin: "settled")
        let cleanup = try version(a, "tidied", [(a, 7), (c, 3)], kind: .branch, origin: "settled", resolves: [side.digest, cut.digest], isGone: true)
        let first: [SyncItemVersion] = [try version(a, "gone", [(a, 1)]), edited, damaged, origin, branch, deletion, before, only, side,
                                        resolved, cut]
        for version in first { insert(try await a.sealed(version)) }
        try await b.coordinator.refresh()
        for version in [gone, covering, settled, cleanup] { insert(try await a.sealed(version)) }
        try await b.coordinator.refresh()
        try b.edit(edited.itemID, "SYNTHETIC-edited", "synthetic-local")
        _ = try b.vault.createTextCredential(.init(name: "SYNTHETIC-LOCAL", value: "synthetic"), using: .accepted)
        let built = try b.vault.buildSyncVersions(try await b.buildContext).map { try $0.version() }
        XCTAssertEqual(built.count, 2)
        _ = try b.damage(damaged.itemID)

        func assertLists(_ versions: [SyncItemVersion], _ message: String, line: UInt = #line) async throws -> SyncHead {
            let head = try await b.coordinator.makeHead(), chain = try await b.pass.chain
            let expected: [SyncHead.Version] = versions.map(\.listing).sorted { $0.itemID < $1.itemID }
            XCTAssertEqual(head.versions, expected, message, line: line)
            let open: [SyncHead.Branch] = [branch, deletion].map { .init(originID: origin.itemID, branchID: $0.itemID) }
            XCTAssertEqual(head.branches, open, message, line: line)
            XCTAssertEqual(head.chainDigest, chain.tip.digest, message, line: line)
            XCTAssertEqual(head.chainPosition, chain.state.position, message, line: line)
            XCTAssertEqual(head.epoch, chain.state.newestEpoch, message, line: line)
            return head
        }
        let saved: [SyncItemVersion] = [gone, origin, branch, deletion, settled, resolved, cleanup]
        let one = try await assertLists(saved + [edited, covering, only], "before the send")
        let permit = try await b.buildContext.permit
        for version in built {
            try b.vault.confirmSyncVersion(itemID: version.itemID, digest: version.digest, wrapEpoch: 1, systemFields: Data(), permit: permit)
        }
        let two = try await assertLists(saved + built + [covering, only], "confirmed")
        XCTAssertGreaterThan(two.counter, one.counter)
        XCTAssertGreaterThan(one.counter, try XCTUnwrap(built.compactMap { $0.vector.counter(for: b.identity.deviceID) }.max()))
        try await a.remove(c.admission)
        try await b.coordinator.refresh()
        let last = try await assertLists(saved + built + [before], "C was removed")
        XCTAssertEqual(last.epoch, 2)
        let nothing = try b.vault.syncHeadLists(libraryID: Mac.id("another library"))
        XCTAssertTrue(nothing.versions.isEmpty && nothing.branches.isEmpty)

        insert(try await b.sealed(last))
        for mac in [a, b] {
            try await mac.coordinator.refresh()
            XCTAssertEqual(try mac.keptHead(b.admission), last)
        }
    }

    /// While an edit conflict is open, CloudKit has its other side and not the version that is applied here. Of the two,
    /// one that is withdrawn at a departure is not listed.
    func testThisMacsHeadListsTheOtherSideOfAConflict() async throws {
        for isByTheLeaver in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], id = Mac.id("item")
            let (one, other) = isByTheLeaver ? (a, c) : (c, a)
            let applied = try one.version(id, [(one, 1)], content: Mac.content("SYNTHETIC-ONE"))
            let side = try other.version(id, [(one, 1), (other, 1)], content: Mac.content("SYNTHETIC-ONE", "synthetic-side"))
            insert(try await one.sealed(applied))
            try await b.coordinator.refresh()
            try b.edit(id, "SYNTHETIC-ONE", "synthetic-local")
            insert(try await other.sealed(side))
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [id])
            var listed = try await b.coordinator.makeHead().versions
            XCTAssertEqual(listed, [side.listing], "by the leaver: \(isByTheLeaver)")
            try await a.remove(c.admission)
            try await b.coordinator.refresh()
            listed = try await b.coordinator.makeHead().versions
            XCTAssertEqual(listed, [(isByTheLeaver ? applied : side).listing], "by the leaver: \(isByTheLeaver)")
        }
    }

    /// What it would list is not known to be all there is, or this Mac may not speak for itself.
    func testNoHeadIsBuiltBeforeAnAppliedFetch() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        _ = try await b.coordinator.makeHead()
        b.transport.failNext(.fetch, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        await assertThrows(SyncCoordinatorError.notApplied) { try await b.coordinator.makeHead() }
        try await b.coordinator.refresh()
        _ = try await b.coordinator.makeHead()
        // An envelope for this Mac that does not arrive.
        var bare = try record(try await a.rotate().recordName)
        let whole = bare
        bare.envelopes = nil
        insert(bare)
        try await b.coordinator.refresh()
        await assertThrows(SyncCoordinatorError.epochKeyMissing) { try await b.coordinator.makeHead() }
        insert(whole)
        try await a.remove(b.admission)
        try await b.coordinator.refresh()
        await assertThrows(SyncCoordinatorError.notApplied) { try await b.coordinator.makeHead() }
    }

    // MARK: Stops

    /// The pass stops after each of its commits in turn, and the next one ends where an undisturbed one does.
    func testAStopAfterAnyCommitLosesNothingThatAHeadSaid() async throws {
        func prepared() async throws -> (Mac, [SyncDigest]) {
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE"))
            let final = try await c.signedHead(3, listing: [version.listing])
            insert(try await c.sealed(final))
            insert(try await c.sealed(version))
            var bad = try await a.head(7)
            bad.name = SyncRecordName.head(Mac.id("stranger")).text
            insert(bad)
            let ahead = try await a.head(8, listing: [version.listing], at: 9, digest: Mac.digest("other"))
            insert(ahead)
            try await c.leave(naming: final)
            b.budget = 1
            try await b.relaunch()
            return (b, [try a.admission, final.memberAdmission])
        }
        func end(_ mac: Mac, _ admissions: [SyncDigest]) async throws -> [String] {
            let evidence = try await mac.pass.evidence, state = try await mac.state
            return try state + admissions.map { "head \(try mac.keptHead($0)?.counter ?? 0) \(evidence[$0].map { "\($0)" } ?? "")" }
                + mac.stagedHeads
        }
        let undisturbed = try await prepared(), counting = SyncCommitObserver()
        try undisturbed.0.observe(counting)
        try await undisturbed.0.coordinator.refresh()
        try undisturbed.0.stopObserving(counting)
        let expected = try await end(undisturbed.0, undisturbed.1)
        XCTAssertEqual(Array(expected.suffix(2)), ["head 8 ahead", "head 3 "])
        XCTAssertGreaterThan(counting.count, 8)
        for allowed in 0..<counting.count {
            try await startOver()
            let (b, admissions) = try await prepared(), stop = SyncCommitObserver(allowing: allowed)
            try b.observe(stop)
            do {
                try await b.coordinator.refresh()
                XCTFail("stopped after \(allowed) commits")
            } catch {}
            try b.stopObserving(stop)
            try await b.relaunch()
            try await b.coordinator.refresh()
            let state = try await end(b, admissions)
            XCTAssertEqual(state, expected, "stopped after \(allowed) commits")
        }
    }
}
