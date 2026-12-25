import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The forks that a restore meets: nobody is asked about one before the statement that set the key.
extension SyncRestoreFlowTests {
    private func names(_ branch: SyncForkBranch) -> Set<String> { Set(branch.members.map(\.member.displayName)) }

    /// The statement's branch is the library's, whatever lies beside its ancestry.
    func testAForkBeforeTheKeyIsDecidedByIt() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        let (_, ofB) = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        // A has not heard of B's side, and sets the key on its own.
        server.withhold(from: "A") { $0 == ofB.recordName.text }
        try await set(on: a)
        let preview = try await preview()
        XCTAssertEqual(Set(preview.members), ["A", "B", "C"])
        XCTAssertEqual(preview.missing, 0)
    }

    /// Below the key the person decides, one fork after another, and each choice is followed at once from the same scan.
    func testForksAfterTheKeyAreChosenInTurn() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        let first = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        try await c.join(addedBy: a)
        try await a.coordinator.refresh()
        let second = try await fork(a, { try await a.rotate() }, { try await c.remove(b.admission) })
        for isRotation in [true, false] {
            let asked = try await find(), fork = try openFork(asked)
            XCTAssertEqual(fork.predecessor, first.0.predecessor)
            XCTAssertEqual(Set(fork.branches.map(names)), [["A", "B", "C"], ["A", "B", "D"]])
            let again = try await choose(first.0, of: asked), next = try openFork(again)
            XCTAssertEqual(next.predecessor, second.0.predecessor)
            XCTAssertEqual(Set(next.branches.map(names)), [["A", "B", "C"], ["A", "C"]])
            await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await reader.choose(fork.branches[0]) }
            let count = scans.count
            let preview = try preview(try await choose(isRotation ? second.0 : second.1, of: again))
            XCTAssertEqual(Set(preview.members), isRotation ? ["A", "B", "C"] : ["A", "C"])
            XCTAssertEqual(scans.count, count)
        }
        // The choice reads nothing, so only the reader itself can say that the account is another by now.
        let answer = try await find()
        r.openGate(account: "synthetic-other")
        await assertThrows(SyncTransportError.stalePermit) { try await choose(first.1, of: answer) }
        r.openGate()
        let other = try await choose(first.1, of: answer)
        XCTAssertEqual(try Set(preview(other).members), ["A", "B", "D"])
    }

    /// The key set twice at one place: one of the two Macs is not the person's, and nothing but the person knows which.
    func testTwoStatementsThatSetTheKeyAreAFork() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], c = try mac("C")
        let (ofA, ofB) = try await fork(a, { try await self.set(on: a) }, { try await self.set(on: b) })
        let first = try await find(), asked = try openFork(first)
        XCTAssertEqual(Set(asked.branches.map(\.child)), [ofA.digest, ofB.digest])
        for branch in asked.branches { XCTAssertEqual(branch.recoveryKeyChanges.map(\.kind), [.set]) }
        let either = try await choose(ofB, of: first)
        XCTAssertEqual(try Set(preview(either).members), ["A", "B"])
        // A goes on, on its own side.
        server.withhold(from: "A") { $0 == ofB.recordName.text }
        try await a.add(c)
        let answer = try await find(), chosen = try await choose(ofA, of: answer)
        XCTAssertEqual(try Set(preview(chosen).members), ["A", "B", "C"])
    }

    /// On this side another Mac has taken the key away, when the person looks there.
    func testASideWithoutTheKey() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C")
        b.clock.advance(by: 500)
        let (ofA, ofB) = try await fork(a, { try await a.add(c) }, { try await self.removeKey(on: b) })
        let answer = try await find(), asked = try openFork(answer)
        XCTAssertEqual(asked.branches.first { $0.child == ofB.digest }?.recoveryKeyChanges.map(\.kind), [.removed])
        let ended = try await choose(ofB, of: answer)
        XCTAssertEqual(ended, .keyEnded(ofB.createdAt))
        let again = try await find(), there = try await choose(ofA, of: again)
        XCTAssertEqual(try Set(preview(there).members), ["A", "B", "C"])
    }

    /// B follows the side that the person does not choose, so what it lists is not missing on the other one, also if it
    /// writes under an epoch that only its side has. It counts as a Mac without a head.
    func testAHeadOnTheOtherSideSaysNothing() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C")
        let (ofA, ofB) = try await fork(a, { try await a.add(c) }, { try await b.rotate() })
        b.clock.advance(by: 500)
        let listed = try b.version(Mac.id("theirs"), [(b, 1)], content: Mac.content("SYNTHETIC-THEIRS")).listing
        for epoch in [UInt32(1), 2] {
            let head = try await b.signedHead(listing: [listed], at: ofB.position, digest: ofB.digest, epoch: epoch)
            insert(try await b.sealed(head))
            let asked = try await find(), theirs = try preview(try await choose(ofB, of: asked))
            XCTAssertEqual(theirs.missing, 1, "epoch \(epoch)")
            XCTAssertEqual(theirs.lastActivity, head.writtenAt, "epoch \(epoch)")
            let again = try await find(), ours = try preview(try await choose(ofA, of: again))
            XCTAssertEqual([ours.missing, ours.needsUpdate], [0, 0], "epoch \(epoch)")
            XCTAssertEqual(ours.lastActivity, ofA.createdAt, "epoch \(epoch)")
        }
    }

    /// The person has closed the sheet while the records are read, and nobody waits for the rest of the library. A choice that
    /// got no answer can be made again.
    func testACancelledTaskEndsTheReading() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        try a.create("SYNTHETIC-A")
        try await a.sync()
        let (ofA, _) = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        let answer = try await find(), asked = try openFork(answer)
        for side in asked.branches {
            let reading = Task { [reader] in try await reader!.choose(side) }
            reading.cancel()
            guard case .failure(let error) = await reading.result else { return XCTFail("it has read them all") }
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let later = try preview(try await choose(ofA, of: answer))
        XCTAssertEqual(later.credentials, 1)
        XCTAssertEqual(Set(later.members), ["A", "B", "C"])
        XCTAssertEqual(scans.count, 1)
    }

    /// The Mac that was lost signs a statement beside the Remove that ended it, and saves a copy of the Remove with another
    /// recovery envelope, which the anchor does not cover, but without its signature. If that copy counted as one that set
    /// the key, the Remove would be on one side of a fork that the person has to decide.
    func testACopyOfTheRemoveMakesNoFork() async throws {
        for hasCopy in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], d = try mac("D")
            // The one that the person lost with B.
            try await set(on: a, .generate())
            try await b.coordinator.refresh()
            let (remove, _) = try await fork(a, { try await self.remove(b, by: a) }, { try await b.add(d) })
            if hasCopy {
                var bytes = remove.bytes
                bytes[remove.signedBytes.count - 1] ^= 1
                let copy = try SyncStatement(bytes: bytes)
                XCTAssertNotEqual(copy.recoveryEnvelope, remove.recoveryEnvelope)
                let found = try await a.pass.chain.path[0].digest
                XCTAssertTrue(try key.anchors(copy, foundDigest: found))
                insert(try await record(copy, of: b))
            }
            let preview = try await preview()
            XCTAssertEqual(Set(preview.members), ["A", "C"], "copy: \(hasCopy)")
            XCTAssertEqual(preview.missing, 0)
        }
    }

    /// Before the content takes the place of what is here, the library is read again, with the same choices, and no other
    /// one. A reading that fails leaves the choices for the next one, and no answer from half a stage.
    func testReadingAgainKeepsTheChoices() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        createOther(Self.before)
        let (ofA, ofB) = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        let sides = try openFork(try await find())
        r.transport.pageSize = 1
        r.transport.failNext(.scanZone, with: .networkUnavailable, after: 1)
        await assertThrows(SyncTransportError.networkUnavailable) { try await reader.readAgain() }
        XCTAssertEqual(try stagedRows, 1)
        for branch in sides.branches {
            await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await reader.choose(branch) }
        }
        let asked = try await reader.readAgain()
        XCTAssertEqual(try openFork(asked), sides)
        let first = try preview(try await choose(ofB, of: asked))
        XCTAssertEqual(Set(first.members), ["A", "B", "D"])
        let before = scans.count
        let same = try await reader.readAgain()
        XCTAssertEqual(same, .preview(first, isChanged: false))
        XCTAssertEqual(scans.count, before + 1)

        insert(try await b.item(Mac.id("item"), [(b, 1)], "SYNTHETIC-ONE"))
        r.transport.failNext(.scanZone, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await reader.readAgain() }
        let next = try await reader.readAgain(), later = try preview(next)
        XCTAssertEqual(next, .preview(later, isChanged: false), "the choice stands, whatever else is new")
        XCTAssertEqual([later.credentials, first.credentials], [1, 0])
        XCTAssertNotEqual(later.digests, first.digests)

        // The side that was chosen is gone, and a new one is there.
        let whole = try record(ofB.recordName)
        server.deleteRecord(named: whole.name, in: Mac.libraryID)
        let gone = try await reader.readAgain(), other = try preview(gone)
        XCTAssertEqual(gone, .preview(other, isChanged: true), "nobody chose this side")
        XCTAssertEqual(Set(other.members), ["A", "B", "C"])
        let settled = try await reader.readAgain()
        XCTAssertEqual(settled, .preview(other, isChanged: false))
        insert(whole)
        let again = try openFork(try await reader.readAgain())
        XCTAssertEqual(Set(again.branches.map(\.child)), [ofA.digest, ofB.digest])
    }

    /// Only an update can tell what such a statement did, a removal of the key included.
    func testAStatementInANewerFormatEndsIt() async throws {
        let a = try await restorable("A")[0], rotation = try await a.rotate()
        var newer = try record(rotation.recordName)
        newer.formatVersion = 2
        insert(newer)
        let answer = try await find()
        XCTAssertEqual(answer, .needsNewerVersion)
    }

    /// Each statement that does not open, or whose predecessor is not there, is one of those missing.
    func testStatementsThatAreNotThere() async throws {
        let macs = try await restorable("A", "B"), a = macs[0]
        let rotations = [try await a.rotate(), try await a.rotate(), try await a.rotate()]
        let whole = try rotations.map { try record($0.recordName) }
        server.deleteRecord(named: whole[0].name, in: Mac.libraryID)
        try await assertLacks(1, "the second does not follow anything")
        var damaged = whole[1]
        damaged.body = Data(count: 100)
        insert(damaged)
        try await assertLacks(2, "the second does not open, and the third does not follow anything")
        whole.forEach(insert)
        try await assertLacks(0)
    }
}
