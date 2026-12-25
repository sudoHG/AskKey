import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The choice at a fork, and the Rotate it owes.
extension SyncFreezeTests {
    /// A, B and C, of which A and B each add a Mac at the same time, so that neither side has a new epoch. A credential
    /// of A's that agents may use everywhere has an edit that no side has applied yet.
    struct Fork {
        let a: Mac, b: Mac, c: Mac
        /// The Mac that A added.
        let d: Mac
        let ofA: SyncStatement, ofB: SyncStatement
    }

    /// Both statements reach the server though each names the same predecessor, `second` first. Each Mac follows its own.
    func fork(_ mac: Mac, _ first: @escaping @MainActor () async throws -> SyncStatement,
              _ second: () async throws -> SyncStatement) async throws -> (SyncStatement, SyncStatement) {
        server.ignoresChangeTags = true
        defer { server.ignoresChangeTags = false }
        let hold = mac.transport.holdNext(.send, at: .request)
        let task = Task { try await first() }
        await hold.reached()
        let other = try await second()
        await hold.release()
        return (try await task.value, other)
    }

    func forked(refreshing: Bool = true) async throws -> Fork {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], d = try mac("D"), e = try mac("E")
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE", permission: .allowed))
        for mac in macs { try await mac.coordinator.refresh() }
        let (ofA, ofB) = try await fork(a, { try await a.add(d) }, { try await b.add(e) })
        insert(try await a.item(Mac.id("item"), [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .allowed))
        if refreshing {
            for mac in macs {
                try await mac.coordinator.refresh()
                try await assertFreeze(.fork, on: mac, mac.name)
                XCTAssertEqual(try mac.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
            }
        }
        return Fork(a: a, b: b, c: macs[2], d: d, ofA: ofA, ofB: ofB)
    }

    /// The branch that starts with `statement`, as `mac` shows it now.
    func branch(_ statement: SyncStatement, on mac: Mac) async throws -> SyncForkBranch {
        let forks = try await mac.coordinator.openForks
        return try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == statement.digest })
    }

    /// The person chooses this branch, and then the schedule fetches (`SyncSchedule.localChange`), which brings the Rotate.
    /// Its failure is none of the choice.
    func choose(_ statement: SyncStatement, on mac: Mac, fetches: Bool = true) async throws {
        try await mac.coordinator.choose(try await branch(statement, on: mac), using: .allow)
        if fetches { try? await mac.coordinator.refresh() }
    }

    private func rotations(on mac: Mac) async throws -> Int { try await mac.pass.chain.path.count { $0.kind == .rotate } }

    /// The statements on the server.
    var statementCount: Int { server.records(in: Mac.libraryID).count { $0.name.hasPrefix("s_") } }

    // MARK: Showing

    /// Each side with its members, those that signed there and what became of the recovery key, on the Mac that follows
    /// neither and on one that follows its own.
    func testTheChooserShowsBothSides() async throws {
        let fork = try await forked(), (a, b, c) = (fork.a, fork.b, fork.c)
        let key = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: Mac.libraryID)
        let grant = try await a.grant(.setRecoveryKey(key.publicKeys))
        try await a.coordinator.append(approvedBy: grant) { pass in
            SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
        }
        try await b.remove(a.admission)
        let founder = try a.admission
        for mac in [a, b, c] {
            try await mac.coordinator.refresh()
            let forks = try await mac.coordinator.openForks
            XCTAssertEqual(forks.map(\.predecessor), [fork.ofA.predecessor])
            XCTAssertEqual(forks.first?.branches.map(\.child), [fork.ofA.digest, fork.ofB.digest].sorted())
            let left = try await branch(fork.ofA, on: mac), right = try await branch(fork.ofB, on: mac)
            XCTAssertEqual(Set(left.members.map(\.member.displayName)), ["A", "B", "C", "D"], mac.name)
            XCTAssertEqual(left.signers.map(\.member.displayName), ["A"])
            XCTAssertEqual(left.recoveryKeyChanges, [.init(kind: .set, signer: founder)])
            XCTAssertEqual(Set(right.members.map(\.member.displayName)), ["B", "C", "E"])
            XCTAssertEqual(right.signers.map(\.member.displayName), ["B"])
            XCTAssertEqual(right.recoveryKeyChanges, [])
        }
        try await choose(fork.ofA, on: c)
        let forks = try await c.coordinator.openForks
        XCTAssertEqual(forks, [])
    }

    // MARK: Choosing

    /// Either side can be chosen, by the Mac that follows neither and by one that follows its own. The choice ends the
    /// freeze, applies what it held back, and a Rotate comes before anything else.
    func testEitherSideCanBeChosen() async throws {
        for (takesOwn, name) in [(true, "A"), (false, "A"), (true, "C"), (false, "C")] {
            try await startOver()
            let fork = try await forked(), mac = name == "A" ? fork.a : fork.c, chosen = takesOwn ? fork.ofA : fork.ofB
            try await choose(chosen, on: mac)
            try await assertFreeze(nil, on: mac)
            let pass = try await mac.pass
            XCTAssertEqual(pass.chain.path.suffix(2).map(\.kind), [.add, .rotate])
            XCTAssertTrue(pass.chain.path.contains(chosen))
            XCTAssertEqual(pass.chain.state.newestEpoch, 2)
            XCTAssertEqual(Set(pass.keyring.epochKeys.keys), [1, 2])
            XCTAssertTrue(pass.allowsBuilding)
            XCTAssertEqual(try mac.vault.syncBinding()?.chosen, [chosen.digest.rawValue])
            XCTAssertEqual(try mac.credentials, ["SYNTHETIC-ONE = synthetic-edit, allowed"])
            XCTAssertEqual(try mac.stagedItems, [])
            // It holds after a relaunch, and owes nothing more.
            let count = statementCount
            try await mac.relaunch()
            try await mac.coordinator.refresh()
            try await assertFreeze(nil, on: mac)
            let tip = try await mac.pass.chain.tip
            XCTAssertEqual(tip, pass.chain.tip)
            XCTAssertEqual(statementCount, count)
        }
    }

    /// Every Mac chooses for itself, and the first one's Rotate does for all. The Mac that leaves its own side drops it.
    func testEveryMacChoosesForItselfAndOneRotates() async throws {
        let fork = try await forked()
        for mac in [fork.c, fork.b, fork.a] {
            try await mac.coordinator.refresh()
            try await assertFreeze(.fork, on: mac)
            try await choose(fork.ofA, on: mac)
            try await assertFreeze(nil, on: mac)
        }
        let tips = [try await fork.a.pass.chain.tip, try await fork.b.pass.chain.tip, try await fork.c.pass.chain.tip]
        XCTAssertEqual(tips, [tips[0], tips[0], tips[0]])
        XCTAssertEqual(tips[0].kind, .rotate)
        let count = try await rotations(on: fork.b)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(statementCount, 6, "Found, two Adds before the fork, two at it, one Rotate")
    }

    /// Two Macs choose the same side at once: the server takes one Rotate, and the other Mac finds that it needs none.
    func testTwoMacsThatChooseAtOnceRotateOnce() async throws {
        let fork = try await forked(), (a, c) = (fork.a, fork.c)
        let hold = c.transport.holdNext(.send, at: .request)
        let slower = Task { try await self.choose(fork.ofA, on: c) }
        await hold.reached()
        try await choose(fork.ofA, on: a)
        await hold.release()
        try await slower.value
        let theirs = try await a.pass.chain.tip, ours = try await c.pass.chain.tip, count = try await rotations(on: c)
        XCTAssertEqual(ours, theirs)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(statementCount, 6)
        XCTAssertNil(try c.stored)
        try await assertFreeze(nil, on: c)
    }

    /// Without a network the choice stands and nothing goes out, nor before the wait has ended that a call asked for. The
    /// Rotate follows after the next complete fetch, also when the App was started anew in between.
    func testTheRotateFollowsLater() async throws {
        for stop in ["lost", "relaunched", "waiting"] {
            try await startOver()
            let fork = try await forked(), c = fork.c
            if stop == "waiting" {
                await c.coordinator.wait.note(SyncTransportError.networkUnavailable, at: c.clock.now())
            } else {
                c.transport.failNext(.send, with: .networkUnavailable)
            }
            try await choose(fork.ofB, on: c)
            try await assertFreeze(nil, on: c)
            XCTAssertEqual(try c.stored == nil, stop == "waiting", "nothing is signed in the wait")
            var pass = try await c.pass
            XCTAssertTrue(pass.owesRotation)
            XCTAssertFalse(pass.allowsBuilding, "no content before it")
            if stop == "relaunched" {
                try await c.relaunch()
                c.transport.failNext(.fetch, with: .networkUnavailable)
                await assertThrows(SyncTransportError.networkUnavailable) { try await c.coordinator.refresh() }
            }
            await assertThrows(SyncHeldBack(reason: .networkUnavailable)) { try await c.coordinator.refresh() }
            pass = try await c.pass
            XCTAssertTrue(pass.owesRotation)
            XCTAssertEqual(statementCount, 5, stop)
            c.clock.advance(by: 30)
            try await c.coordinator.refresh()
            pass = try await c.pass
            XCTAssertEqual(pass.chain.tip.kind, .rotate)
            XCTAssertFalse(pass.owesRotation)
            XCTAssertTrue(pass.allowsBuilding)
        }
    }

    /// What this Mac found in conflict is built as soon as the Rotate is on the chain, and not before.
    func testNothingIsBuiltBeforeTheRotate() async throws {
        for isDelayed in [true, false] {
            try await startOver()
            let fork = try await forked(), c = fork.c
            try c.edit(Mac.id("item"), "SYNTHETIC-ONE", "synthetic-local")
            if isDelayed { c.transport.failNext(.send, with: .other) }
            try await choose(fork.ofA, on: c)
            XCTAssertEqual(try c.vault.syncConflicts().map(\.itemID), [Mac.id("item")])
            XCTAssertEqual(try c.vault.syncBuiltVersions().map(\.epoch), isDelayed ? [] : [2])
            try await c.coordinator.refresh()
            XCTAssertEqual(try c.vault.syncBuiltVersions().map(\.epoch), [2])
        }
    }

    /// A Remove above the fork has a new epoch too.
    func testARemoveOnTheChosenSideNeedsNoRotate() async throws {
        let fork = try await forked(), c = fork.c
        try await fork.b.remove(fork.ofB.digest)
        try await c.coordinator.refresh()
        let isTold = expectation(description: "what waited may go")
        c.vault.onSyncChange { isTold.fulfill() }
        try await choose(fork.ofB, on: c)
        await fulfillment(of: [isTold], timeout: 10)
        let tip = try await c.pass.chain.tip, owes = try await c.pass.owesRotation
        XCTAssertEqual(tip.kind, .remove)
        XCTAssertFalse(owes)
        XCTAssertEqual(statementCount, 6)
    }

    /// While a head speaks against the chosen side, the Rotate would make a fork of its own.
    func testTheRotateWaitsWhileAHeadSaysMore() async throws {
        let fork = try await forked(), (a, c) = (fork.a, fork.c)
        insert(try await a.head(at: 9, digest: Mac.digest("other")))
        try await c.coordinator.refresh()
        try await choose(fork.ofA, on: c)
        try await assertFreeze(.ahead, on: c)
        try await c.coordinator.refresh()
        XCTAssertEqual(statementCount, 5)
        insert(try await a.head())
        try await c.coordinator.refresh()
        try await assertFreeze(nil, on: c)
        XCTAssertEqual(statementCount, 6)
    }

    /// The choice asks nobody and is done once it has applied. The Rotate comes with the next fetch. What the append itself
    /// reads first counts too, when it brings a head that shows more.
    func testTheRotateIsNoPartOfTheChoice() async throws {
        let fork = try await forked(), (a, c) = (fork.a, fork.c), reads = Reasons(), server = server
        let head = try await a.head(at: 9, digest: Mac.digest("other"))
        try await c.relaunch { SyncObservedReads(base: $0, starting: { _ in
            _ = reads.append("read")
            if reads.values.count == 3 { server.insert(head, in: Mac.libraryID) }
        }) }
        try await c.coordinator.refresh()
        try await choose(fork.ofA, on: c, fetches: false)
        try await assertFreeze(nil, on: c)
        XCTAssertEqual(try c.credentials, ["SYNTHETIC-ONE = synthetic-edit, allowed"])
        XCTAssertEqual(reads.values.count, 1)
        XCTAssertEqual(statementCount, 5)
        try await c.coordinator.refresh()
        XCTAssertEqual(reads.values.count, 3)
        try await assertFreeze(.ahead, on: c)
        XCTAssertEqual(statementCount, 5)
        insert(try await a.head())
        try await c.coordinator.refresh()
        try await assertFreeze(nil, on: c)
        XCTAssertEqual(statementCount, 6)
    }

    /// A Rotate that fails does not hide that the items of the same refresh did. It is told when nothing else went wrong.
    func testAFailedRotateDoesNotHideTheItems() async throws {
        for failsItems in [true, false] {
            try await startOver()
            let fork = try await forked(), c = fork.c, reads = Reasons()
            try await choose(fork.ofA, on: c, fetches: false)
            try await c.relaunch { base in
                SyncObservedReads(base: base, starting: { _ in _ = reads.append("read") }, then: { _ = reads.append("then") })
            }
            // After the first read, the chain is the last thing that is stored.
            let stop = SyncCommitObserver()
            let ending = SyncCommitObserver { _ in if failsItems, reads.values == ["read", "then"] { stop.refuseAll() } }
            for observer in [stop, ending] { try c.observe(observer) }
            c.transport.failNext(.fetchRecords, with: .networkUnavailable)
            if failsItems {
                await assertThrows(SyncCommitObserver.Refused()) { try await c.coordinator.refresh() }
            } else {
                await assertThrows(SyncTransportError.networkUnavailable) { try await c.coordinator.refresh() }
            }
            for observer in [stop, ending] { try c.stopObserving(observer) }
            XCTAssertEqual(statementCount, 5)
        }
    }

    /// The Rotate would be refused, or nobody could read what it brings: the chain goes on in a format that only an update
    /// reads, this Mac lacks the key of an epoch, or a Leave is pending, whose own Rotate does for both. A refresh goes on.
    func testTheRotateWaitsForWhatItNeeds() async throws {
        for (index, name) in ["newer", "envelope", "leave"].enumerated() {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], d = try mac("D"), e = try mac("E")
            var whole: SyncFetchedRecord?
            if index == 1 {
                var bare = try record(try await a.rotate().recordName)
                (whole, bare.envelopes) = (bare, nil)
                try await b.coordinator.refresh()
                insert(bare)
            }
            let (ofA, _) = try await fork(a, { try await a.add(d) }, { try await b.add(e) })
            let reads = Reasons()
            try await c.relaunch { SyncObservedReads(base: $0, starting: { _ in _ = reads.append("read") }) }
            try await c.coordinator.refresh()
            c.transport.failNext(.fetch, with: .other)
            await assertThrows(SyncTransportError.other) { try await c.coordinator.refresh() }
            try await choose(ofA, on: c, fetches: false)
            var newer = try record(ofA.recordName)
            (newer.name, newer.formatVersion) = (SyncRecordName.statement(Mac.digest("newer")).text, 2)
            if index == 0 { insert(newer) }
            // Its final head never arrives.
            let leave = index == 2 ? try await a.leave(naming: a.signedHead()) : nil
            let count = statementCount
            for _ in 0..<2 {
                let before = reads.values.count
                try await c.coordinator.refresh()
                XCTAssertEqual(reads.values.count, before + 1, "\(name): nothing is tried")
                let pass = try await c.pass
                XCTAssertTrue(pass.owesRotation, name)
                XCTAssertFalse(pass.allowsBuilding, name)
                XCTAssertEqual(statementCount, count, name)
            }
            guard whole != nil || leave != nil else { continue }
            if let whole { insert(whole) }
            c.clock.advance(by: 10 * 60)
            try await c.coordinator.refresh()
            let allows = try await c.pass.allowsBuilding
            XCTAssertTrue(allows)
            XCTAssertEqual(statementCount, count + 1)
            if let leave {
                let tip = try await c.pass.chain.tip
                XCTAssertEqual(tip.body, .rotate(leaves: [leave.digest], newEpoch: 2, departed: [], recoveryKey: .keep))
            }
        }
    }

    /// The chain forks once more on the side that is chosen: it stays frozen until that one is chosen too.
    func testEveryOpenForkIsChosen() async throws {
        let fork = try await forked(), (a, c, d) = (fork.a, fork.c, fork.d)
        try await d.join(addedBy: a)
        // D follows the ancestry of its Add, and has rotated for it.
        try await a.coordinator.refresh()
        let (ofA, _) = try await self.fork(a, { try await a.rotate() }, { try await d.rotate() })
        try await c.coordinator.refresh()
        let count = statementCount
        try await choose(fork.ofA, on: c)
        try await assertFreeze(.fork, on: c)
        let forks = try await c.coordinator.openForks
        XCTAssertEqual(forks.map(\.predecessor), [ofA.predecessor])
        try await choose(ofA, on: c)
        try await assertFreeze(nil, on: c)
        XCTAssertEqual(try c.vault.syncBinding()?.chosen, [fork.ofA.digest.rawValue, ofA.digest.rawValue])
        let tip = try await c.pass.chain.tip
        XCTAssertEqual(tip, ofA)
        XCTAssertEqual(statementCount, count, "both sides of the last fork had rotated")
    }

    /// A Mac that joins above a fork has chosen its Add's side, and owes the same Rotate, but not before it is a member.
    func testAMacThatJoinsAboveAForkRotates() async throws {
        let fork = try await forked(), d = fork.d
        try d.begin()
        let joined = try await d.coordinator.join(transcript: Mac.transcript("D"), addedBy: fork.a.card)
        XCTAssertEqual(joined, .joined)
        try await d.coordinator.refresh()
        XCTAssertEqual(statementCount, 5)
        try d.becomeMember()
        try await d.coordinator.refresh()
        try await assertFreeze(nil, on: d)
        let path = try await d.pass.chain.path
        XCTAssertEqual(path.suffix(2).map(\.kind), [.add, .rotate])
    }

    // MARK: The other side

    /// The person chose the side on which this Mac was removed.
    func testTheChosenSideRemovedThisMac() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], own = try c.admission
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE", permission: .allowed))
        try await c.coordinator.refresh()
        let (_, removal) = try await fork(a, { try await a.rotate() }, { try await b.remove(own) })
        try await c.coordinator.refresh()
        try await assertFreeze(.fork, on: c)
        let shown = try await branch(removal, on: c)
        XCTAssertFalse(shown.members.contains { $0.digest == own })
        try await c.coordinator.choose(shown, using: .allow)
        let ended = try await c.pass.update.ended, count = statementCount
        XCTAssertEqual(ended, .removed)
        XCTAssertEqual(try c.vault.syncBinding()?.state, .removed)
        XCTAssertEqual(try c.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"], "it keeps its library")
        await assertThrows(SyncTransportError.stalePermit) { try await c.coordinator.refresh() }
        XCTAssertEqual(statementCount, count)
    }

    /// An append that was to follow the side not chosen will never be on the chain: it goes, its grant ends, and the
    /// calls work again.
    func testAnAppendOfTheOtherSideIsDropped() async throws {
        let fork = try await forked(), b = fork.b, f = try mac("F")
        let consent = try await b.consent(toAdd: f)
        b.transport.failNext(.send, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.add(f, approvedBy: consent) }
        let stored = try SyncStatement(bytes: XCTUnwrap(b.stored))
        XCTAssertEqual(stored.predecessor, fork.ofB.digest)
        XCTAssertTrue(consent.covers(stored))
        b.transport.failNext(.fetch, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        try await choose(fork.ofA, on: b)
        XCTAssertFalse(consent.covers(stored))
        XCTAssertNil(try b.stored, "with the choice, before anything else is sent")
        try await b.coordinator.refresh()
        let kinds = try await b.pass.chain.path.map(\.kind)
        XCTAssertEqual(kinds, [.found, .add, .add, .add, .rotate])
    }

    /// The same for one that got through and whose answer was lost. It is one side of the fork itself, which stops every
    /// call until the choice; chosen, it is on the chain, and a caller is told.
    func testAnAppendThatIsOneSideOfTheFork() async throws {
        for takesOwn in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], d = try mac("D"), e = try mac("E")
            let consent = try await b.consent(toAdd: e)
            let (ofA, _) = try await fork(a, { try await a.add(d) }, {
                b.transport.failNext(.send, with: .timedOut, after: 1)
                await self.assertThrows(SyncTransportError.timedOut) { try await b.add(e, approvedBy: consent) }
                return try SyncStatement(bytes: XCTUnwrap(b.stored))
            })
            let own = try SyncStatement(bytes: XCTUnwrap(b.stored))
            try await b.coordinator.refresh()
            try await assertFreeze(.fork, on: b)
            await assertThrows(SyncCoordinatorError.forkOpen) { try await b.coordinator.finishAppend(approvedBy: consent) }
            await assertThrows(SyncCoordinatorError.forkOpen) { try await b.rotate() }
            XCTAssertEqual(try b.stored, own.bytes)
            b.transport.failNext(.send, with: .other)
            try await choose(takesOwn ? own : ofA, on: b)
            XCTAssertFalse(consent.covers(own))
            let told = try await b.coordinator.finishAppend(), tip = try await b.pass.chain.tip
            XCTAssertEqual(told?.kind, .rotate)
            XCTAssertEqual(tip.kind, .rotate)
            XCTAssertEqual(tip.predecessor, takesOwn ? own.digest : ofA.digest)
        }
    }

    /// An append that a refresh had settled is not reported as on the chain once its side was not chosen.
    func testASettledAppendOfTheOtherSideIsNotReported() async throws {
        for takesOwn in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], d = try mac("D"), e = try mac("E")
            let consent = try await b.consent(toAdd: e)
            b.transport.failNext(.send, with: .timedOut, after: 1)
            await assertThrows(SyncTransportError.timedOut) { try await b.add(e, approvedBy: consent) }
            let own = try SyncStatement(bytes: XCTUnwrap(b.stored))
            try await b.coordinator.refresh()
            XCTAssertNil(try b.stored)
            // A was offline all the time.
            server.withhold(from: "A") { $0 == own.recordName.text || $0 == SyncRecordName.tip.text }
            server.ignoresChangeTags = true
            let ofA = try await a.add(d)
            server.ignoresChangeTags = false
            try await b.coordinator.refresh()
            let before = await b.coordinator.settled
            XCTAssertEqual(before, own)
            b.transport.failNext(.send, with: .other)
            try await choose(takesOwn ? own : ofA, on: b)
            let settled = await b.coordinator.settled
            XCTAssertEqual(settled, takesOwn ? own : nil)
        }
    }

    /// The Macs of the other side go on there. Neither what their heads say nor an epoch that only that side has freezes
    /// the ones that chose against it.
    func testHeadsOfTheOtherSideFreezeNobody() async throws {
        let fork = try await forked(), (b, c) = (fork.b, fork.c)
        // Only what follows the branch's first statement says where this head stands.
        try await b.add(try mac("F"))
        insert(try await b.head())
        try await c.coordinator.refresh()
        var evidence = try await c.pass.evidence
        XCTAssertEqual(evidence, [try b.admission: .ahead])
        try await choose(fork.ofA, on: c)
        try await assertFreeze(nil, on: c)
        for _ in 0..<2 {
            try await b.rotate()
            insert(try await b.head())
            try await c.coordinator.refresh()
            evidence = try await c.pass.evidence
            XCTAssertEqual(evidence, [:])
            try await assertFreeze(nil, on: c)
        }
        // An epoch that nothing on that side explains is one that C lacks.
        insert(try await b.head(epoch: 7))
        try await c.coordinator.refresh()
        try await assertFreeze(.unopened, on: c)
        // Nor does a head of that side that opens end it, because it says nothing about this one.
        insert(try await b.head(epoch: 1))
        try await c.coordinator.refresh()
        try await assertFreeze(.unopened, on: c)
    }

    /// The fork is what froze the Mac, so its end needs no word from a head that does not open.
    func testAChoiceEndsTheFreezeOverADamagedHead() async throws {
        let fork = try await forked(), (a, c) = (fork.a, fork.c)
        insert(try await a.head())
        try await c.coordinator.refresh()
        try c.damageHead(a.admission)
        try await choose(fork.ofA, on: c)
        try await assertFreeze(nil, on: c)
    }

    // MARK: Consent

    /// The choice needs an open management session and fresh system authentication, and the session it was made in must
    /// still be open when it is stored.
    func testAChoiceNeedsItsSessionAndAuthentication() async throws {
        let fork = try await forked(), c = fork.c, shown = try await branch(fork.ofA, on: c)
        await assertThrows(VaultError.managementAuthenticationRequired) { try await c.coordinator.choose(shown, using: .deny) }
        c.vault.endManagementSession()
        await assertThrows(VaultError.managementAuthenticationRequired) { try await c.coordinator.choose(shown, using: .allow) }
        try c.vault.beginManagementSession(using: .allow)

        let hold = c.transport.holdNext(.fetch)
        let refresh = Task { try await c.coordinator.refresh() }
        await hold.reached()
        let choice = Task { try await c.coordinator.choose(shown, using: .allow) }
        while await c.coordinator.waiting.isEmpty { await Task.yield() }
        c.vault.endManagementSession()
        try c.vault.beginManagementSession(using: .allow)
        await hold.release()
        try await refresh.value
        await assertThrows(VaultError.managementAuthenticationRequired) { try await choice.value }
        try await assertFreeze(.fork, on: c)
        XCTAssertNil(try c.vault.syncBinding()?.chosen)
        let reasons = Reasons()
        try await c.coordinator.choose(shown, using: ManagementAuthenticator { reasons.append($0) })
        XCTAssertEqual(reasons.values, [SyncChoiceCopy.reason])
        try await assertFreeze(nil, on: c)
    }

    /// A fetch that was given longer, because the connection is slow, does not keep the person waiting.
    func testAChoiceDoesNotWaitForASlowFetch() async throws {
        let fork = try await forked(), c = fork.c, coordinator = c.coordinator!, shown = try await branch(fork.ofA, on: c)
        c.transport.failNext(.fetch, with: .timedOut)
        await assertThrows(SyncTransportError.timedOut) { try await coordinator.refresh() }
        let hold = c.transport.holdNext(.fetch)
        let fetch = Task { try await coordinator.refresh() }
        await hold.reached()
        try await coordinator.choose(shown, using: .allow)
        try await assertFreeze(nil, on: c)
        await assertThrows(SyncTransportError.cancelled) { try await fetch.value }
    }

    // MARK: Stops

    /// Stopped after any commit of the choice, of the thaw or of the Rotate, a new coordinator ends in the same state, with
    /// one Rotate. Until the choice is stored the Mac is frozen, and until the thaw no Allow is back.
    func testAStopInAChoice() async throws {
        var fork: Fork!
        func finish(_ c: Mac) async throws {
            try await c.coordinator.refresh()
            if try await !c.coordinator.openForks.isEmpty { try await self.choose(fork.ofB, on: c) }
            let count = try await self.rotations(on: c)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(self.statementCount, 6)
        }
        try await stopEverywhere({
            fork = try await self.forked()
            return fork.c
        }, { try await self.choose(fork.ofB, on: $0) }, again: finish, atLeast: 9) { c, message in
            let binding = try XCTUnwrap(try c.vault.syncBinding())
            XCTAssertTrue(binding.chosen != nil || binding.freeze == .fork, message)
            XCTAssertEqual(try c.credentials.contains { $0.hasSuffix("allowed") }, binding.freeze == nil, message)
        }
    }
}

private final class Reasons: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var values: [String] { lock.withLock { stored } }
    func append(_ reason: String) -> Bool {
        lock.withLock { stored.append(reason) }
        return true
    }
}
