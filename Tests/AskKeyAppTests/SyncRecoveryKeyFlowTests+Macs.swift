import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What two Macs do to each other's key, and what stops a change of it.
extension SyncRecoveryKeyFlowTests {
    // MARK: Two Macs at once

    /// Both create a key. The second one to reach CloudKit shows nothing, and ends.
    func testCreateOnTwoMacsAtOnce() async throws {
        let macs = try await library("A", "B"), (a, b) = (macs[0], macs[1]), late = person(b)
        let flow = try late.begin(late.creation), hold = b.transport.holdNext(.send, at: .request)
        let task = Task { await late.proceed(flow) }
        await hold.reached()
        try await person(a).carryOut(person(a).creation)
        await hold.release()
        await task.value
        XCTAssertEqual(flow.phase, .ended(.noLongerApplies))
        XCTAssertNil(flow.recoveryKey)
        XCTAssertNil(try b.stored)
        try await assertRecovery(macs)
        let key = try await late.key()
        XCTAssertEqual(key.setter, try a.admission)
        XCTAssertFalse(key.isUnsaved)
        // Now it is refused before anything is asked.
        let next = try late.begin(late.creation)
        await late.proceed(next)
        XCTAssertEqual(next.phase, .ended(.noLongerApplies))
        XCTAssertEqual(late.reasons.count, 1)
    }

    /// Both replace the key that both were shown, or one of them removes it. The one that comes later ends without a new key,
    /// also when it began with a key that is no longer set.
    func testAChangeOfAKeyThatIsAnotherByNow() async throws {
        for removes in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = person(macs[0]), b = person(macs[1])
            try await a.carryOut(a.creation)
            try await assertSame(macs)
            let shown = try await b.replacement, flow = try b.begin(shown), hold = macs[1].transport.holdNext(.send, at: .request)
            let task = Task { await b.proceed(flow) }
            await hold.reached()
            try await a.carryOut(removes ? a.removal : a.replacement)
            await hold.release()
            await task.value
            XCTAssertEqual(flow.phase, .ended(.noLongerApplies), "removes \(removes)")
            try await assertRecovery(macs, "removes \(removes)")
            let next = try b.begin(shown)
            await b.proceed(next)
            XCTAssertEqual(next.phase, .ended(.noLongerApplies), "removes \(removes)")
            XCTAssertEqual(b.reasons.count, 1)
        }
    }

    /// A removal is done once the key that the person saw is set no more, whoever ended it, and whether or not the answer came.
    func testARemovalIsDoneOnceThatKeyIsGone() async throws {
        enum Course: CaseIterable { case lostAnswer, anotherTry, replacedMeanwhile }
        for course in Course.allCases {
            try await startOver()
            let macs = try await library("A", "B"), a = person(macs[0]), b = person(macs[1])
            try await a.carryOut(a.creation)
            try await assertSame(macs)
            let flow = try await b.begin(b.removal)
            switch course {
            case .lostAnswer, .anotherTry:
                macs[1].transport.failNext(.send, with: .timedOut, after: course == .lostAnswer ? 1 : 0)
                await b.proceed(flow)
                XCTAssertEqual(flow.phase, .unfinished)
                await b.proceed(flow)
            case .replacedMeanwhile:
                let hold = macs[1].transport.holdNext(.send, at: .request), task = Task { await b.proceed(flow) }
                await hold.reached()
                try await a.carryOut(a.replacement)
                await hold.release()
                await task.value
            }
            XCTAssertEqual(flow.phase, .ended(.done), "\(course)")
            XCTAssertNil(flow.recoveryKey)
            XCTAssertEqual(b.reasons, ["remove the recovery key"])
            XCTAssertFalse(try macs[1].stateKeys.contains(.pendingRecoveryKey))
            try await assertRecovery(macs, "\(course)")
            let isSet = try await macs[0].status.recoveryKey != nil
            XCTAssertEqual(isSet, course == .replacedMeanwhile)
        }
    }

    /// The first key was never confirmed, and its Replace does not get through. Both keys stay unsaved, whichever is on the
    /// chain in the end, until one of them is confirmed.
    func testAReplaceThatFailsWhileAnEarlierKeyIsUnsaved() async throws {
        let macs = try await library("A", "B"), a = macs[0], person = person(a), log = try await a.logged()
        try await person.leaveUnsaved(person.creation)
        let first = try await person.key(), flow = try await person.begin(person.replacement)
        XCTAssertTrue(first.isUnsaved)
        a.transport.failNext(.send, with: .timedOut)
        await person.proceed(flow)
        let batch = try XCTUnwrap(log.batches.last)
        flow.end()
        try await person.relaunch()
        try await assertRecovery(macs)
        var key = try await person.key()
        XCTAssertEqual(key, first)
        try await a.arrive(batch)
        try await assertRecovery(macs)
        key = try await person.key()
        XCTAssertNotEqual(key.statement, first.statement)
        XCTAssertTrue(key.isUnsaved)
        try await person.carryOut(person.replacement)
        try await assertRecovery(macs)
        let isUnsaved = try await person.key().isUnsaved
        XCTAssertFalse(isUnsaved)
        // A choice at a fork may bring either back.
        XCTAssertEqual(try a.vault.syncRecoveryRows(current: nil).unsaved, [first.statement, key.statement])
    }

    /// Another Mac replaces the key while it is on screen. Once this Mac knows that, typing the last group saves nothing.
    func testAKeyThatIsReplacedWhileItIsShown() async throws {
        for knows in [true, false] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = person(macs[1]), person = person(a)
            let flow = try person.begin(person.creation)
            await person.proceed(flow)
            let shown = try await person.key().statement
            try await macs[1].coordinator.refresh()
            try await b.carryOut(b.replacement)
            if knows { try await a.coordinator.refresh() }
            await person.confirm(flow)
            XCTAssertEqual(flow.phase, .ended(knows ? .noLongerApplies : .done))
            XCTAssertEqual(try a.vault.syncRecoveryRows(current: nil).unsaved, knows ? [shown] : [])
            try await assertRecovery(macs)
        }
    }

    // MARK: Members that go

    /// The key goes with the member that set it, whether it is removed or leaves, and no envelope of it stays.
    func testTheKeyGoesWithTheMacThatSetIt() async throws {
        for leaves in [true, false] {
            try await startOver()
            let macs = try await library("A", "B", "C"), left = [macs[0], macs[1]], setter = person(macs[2])
            try macs[0].create(Self.one)
            try await setter.carryOut(setter.creation)
            try await assertRecovery(macs)
            if leaves { try await macs[2].leave() } else { try await remove(macs[2], by: macs[1], recoveryKey: .clear) }
            try await assertRecovery(left, "leaves \(leaves)")
            XCTAssertEqual(envelopes, [], "leaves \(leaves)")
            for mac in left {
                let key = try await mac.status.recoveryKey
                XCTAssertNil(key)
                XCTAssertNil(try mac.keptEnvelope)
            }
            // What the Mac that is gone says is nothing.
            _ = try? await macs[2].coordinator.refresh()
            let key = try await macs[2].status.recoveryKey
            XCTAssertNil(key)
            try await person(macs[1]).carryOut(person(macs[1]).creation)
            try await assertRecovery(left, "leaves \(leaves)")
        }
    }

    /// A Remove that replaces the key goes through the same flow. Unlike the three changes of the key alone it also goes on a
    /// Mac that is frozen, and may end that.
    func testARemoveThatReplacesTheKey() async throws {
        for isFrozen in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), b = self.person(macs[1])
            try a.create(Self.one)
            try await b.carryOut(b.creation)
            try await assertRecovery(macs)
            if isFrozen {
                insert(try await macs[2].head(Self.beyond, at: 9, digest: Mac.digest("other")))
                try await a.coordinator.refresh()
            }
            let freeze = try await a.status.freeze
            XCTAssertEqual(freeze, isFrozen ? .ahead : nil)
            let flow = try person.begin(person.removal(of: macs[2]))
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .showing, "\(String(describing: flow.failure))")
            let key = try await person.key()
            XCTAssertTrue(key.isUnsaved)
            XCTAssertEqual(key.setter, try a.admission)
            let count = try await a.pass.chain.state.members.count
            XCTAssertEqual(count, 2)
            await person.confirm(flow)
            try await assertRecovery([a, macs[1]], "frozen \(isFrozen)")
        }
    }

    /// Its answer is lost, and the flow ends: as with a Replace, its key is unsaved if it arrives.
    func testARemoveThatReplacesTheKeyArrivesLate() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), log = try await a.logged()
        try await person.carryOut(person.creation)
        let flow = try person.begin(person.removal(of: macs[2]))
        a.transport.failNext(.send, with: .timedOut)
        await person.proceed(flow)
        flow.end()
        let batch = try XCTUnwrap(log.batches.last)
        try await assertRecovery(macs)
        try await a.arrive(batch)
        try await assertRecovery([a, macs[1]])
        let isUnsaved = try await person.key().isUnsaved
        XCTAssertTrue(isUnsaved)
        try await person.carryOut(person.replacement)
        try await assertRecovery([a, macs[1]])
    }

    /// The key goes with the Mac that set it, so a Remove of that one neither replaces nor keeps it, and nothing is signed.
    func testARemoveOfTheMacThatSetTheKeyOnlyClearsIt() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), setter = self.person(macs[2])
        try await setter.carryOut(setter.creation)
        try await a.coordinator.refresh()
        let approvals = a.identity.approvals, messages = SyncReadCount(), flow = try person.begin(person.removal(of: macs[2]))
        a.identity.onMessageSignature { _ = messages.next() }
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .unfinished)
        XCTAssertEqual(flow.failure as? SyncChainViolation, .recoveryKeySetter)
        flow.end()
        await assertThrows(SyncChainViolation.recoveryKeySetter) { try await self.remove(macs[2], by: a) }
        XCTAssertNil(try a.stored)
        XCTAssertEqual(a.identity.approvals, approvals)
        XCTAssertEqual(messages.count, 0)
        try await remove(macs[2], by: a, recoveryKey: .clear)
        try await assertRecovery([a, macs[1]])
    }

    // MARK: What refuses a change

    /// A counter that no head sent here has reached.
    private static let beyond: UInt64 = 1_000_000

    private enum Obstacle: CaseIterable {
        case frozen, fork, newer, envelope

        var refusal: SyncRecoveryKeyRefusal {
            switch self {
            case .frozen, .fork: .frozen
            case .newer: .needsNewerVersion
            case .envelope: .envelopeMissing
            }
        }
    }

    /// Two of the `others` bring it before the Mac that has not fetched since.
    private func bring(_ obstacle: Obstacle, by others: [Mac]) async throws {
        switch obstacle {
        case .frozen: insert(try await others[0].head(Self.beyond, at: 9, digest: Mac.digest("other")))
        case .fork:
            server.ignoresChangeTags = true
            defer { server.ignoresChangeTags = false }
            let hold = others[0].transport.holdNext(.send, at: .request), task = Task { try await others[0].rotate() }
            await hold.reached()
            try await others[1].rotate()
            await hold.release()
            _ = try await task.value
        case .newer:
            var newer = try record(try await others[0].rotate().recordName)
            newer.formatVersion = 2
            insert(newer)
        case .envelope:
            // The envelopes of the Rotate are lost.
            var stripped = try record(try await others[0].rotate().recordName)
            stripped.envelopes = nil
            insert(stripped)
        }
    }

    /// Each of the three is refused with its reason before the person is asked for anything.
    func testARefusalComesBeforeTheAuthentication() async throws {
        for obstacle in Obstacle.allCases {
            for isSet in [false, true] {
                try await startOver()
                let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), what = "\(obstacle), set \(isSet)"
                if isSet { try await person.carryOut(person.creation) }
                let changes = isSet ? [try await person.replacement, try await person.removal] : [person.creation]
                try await assertSame(macs)
                try await bring(obstacle, by: Array(macs.dropFirst()))
                try? await a.coordinator.refresh()
                let asked = person.reasons.count, approvals = a.identity.approvals, count = envelopes.count
                for change in changes {
                    let flow = try person.begin(change)
                    await person.proceed(flow)
                    XCTAssertEqual(flow.phase, .ready, what)
                    XCTAssertEqual(flow.failure as? SyncRecoveryKeyRefusal, obstacle.refusal, what)
                    flow.end()
                }
                XCTAssertEqual(person.reasons.count, asked, what)
                XCTAssertEqual(a.identity.approvals, approvals, what)
                XCTAssertNil(try a.stored, what)
                XCTAssertEqual(envelopes.count, count, what)
            }
        }
    }

    /// The same once it comes while the system asks: nothing is signed, and the key waits for another try. Of a newer format
    /// every append says so itself.
    func testARefusalAfterTheAuthentication() async throws {
        for obstacle in Obstacle.allCases {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), approvals = a.identity.approvals
            let flow = try person.begin(person.creation)
            person.whileAsked = { [self] in
                do { try await bring(obstacle, by: Array(macs.dropFirst())) } catch { XCTFail("\(error)") }
            }
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .unfinished, "\(obstacle)")
            if case .newer = obstacle {
                XCTAssertEqual(flow.failure as? SyncCoordinatorError, .needsNewerVersion)
            } else {
                XCTAssertEqual(flow.failure as? SyncRecoveryKeyRefusal, obstacle.refusal, "\(obstacle)")
            }
            XCTAssertEqual(a.identity.approvals, approvals, "\(obstacle)")
            XCTAssertNil(try a.stored, "\(obstacle)")
            guard case .frozen = obstacle else { continue }
            insert(try await macs[1].head())
            try await a.coordinator.refresh()
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .showing)
            XCTAssertEqual(person.reasons.count, 1)
            await person.confirm(flow)
            try await assertRecovery(macs)
        }
    }

    /// A Leave that waits for its Rotate stands in nobody's way, whether it was here before the person was asked or came while
    /// they were: the Rotate goes first, at once.
    func testAPendingLeaveHasItsRotateFirst() async throws {
        for isKnown in [true, false] {
            for index in 0..<3 {
                try await startOver()
                let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), what = "known \(isKnown), change \(index)"
                if index > 0 { try await person.carryOut(person.creation) }
                let change = index == 0 ? person.creation : index == 1 ? try await person.replacement : try await person.removal
                try await assertSame(macs)
                let asked = person.reasons.count
                // Its final head never comes, so the Rotate would wait for it.
                func leave() async throws { _ = try await macs[1].leave(naming: macs[1].signedHead(Self.beyond)) }
                if isKnown {
                    try await leave()
                    try await a.coordinator.refresh()
                } else {
                    person.whileAsked = { do { try await leave() } catch { XCTFail("\(error)") } }
                }
                try await person.carryOut(change)
                let kinds = try await a.pass.chain.path.suffix(3).map(\.kind)
                XCTAssertEqual(kinds, [.leave, .rotate, .recovery], what)
                XCTAssertEqual(person.reasons.count, asked + 1, what)
                try await assertRecovery([a, macs[2]], what)
            }
        }
    }

    /// The App has just started, and has not followed the chain yet. That this Mac was frozen is stored.
    func testAStoredFreezeRefusesBeforeTheAuthentication() async throws {
        let macs = try await library("A", "B", "C"), person = person(macs[0])
        try await bring(.frozen, by: Array(macs.dropFirst()))
        try await macs[0].coordinator.refresh()
        try await person.relaunch()
        let flow = try person.begin(person.creation)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .ready)
        XCTAssertEqual(flow.failure as? SyncRecoveryKeyRefusal, .frozen)
        XCTAssertEqual(person.reasons, [])
    }

    /// What a try has stored does not go again while this Mac is frozen, whether it knew that before the next try or another
    /// coordinator, after the gate was closed, reads it there. The key and its consent wait for the end of it.
    func testAStoredStatementWaitsWhileThisMacIsFrozen() async throws {
        for knows in [true, false] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], person = person(a), signed = a.identity.approvals
            let log = try await a.logged(), flow = try person.begin(person.creation)
            a.transport.failNext(.send, with: .timedOut)
            await person.proceed(flow)
            let stored = try XCTUnwrap(a.stored)
            try await bring(.frozen, by: Array(macs.dropFirst()))
            if knows { try await a.coordinator.refresh() } else { try await a.relaunch() }
            log.clear()
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .unfinished, "knows \(knows)")
            XCTAssertEqual(flow.failure as? SyncRecoveryKeyRefusal, .frozen, "knows \(knows)")
            XCTAssertEqual(try a.stored, stored, "knows \(knows)")
            XCTAssertEqual(envelopes, [], "knows \(knows)")
            if knows { XCTAssertEqual(log.reads, []) }
            insert(try await macs[1].head())
            try await a.coordinator.refresh()
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .showing, "knows \(knows)")
            XCTAssertEqual(person.reasons.count, 1)
            XCTAssertEqual(a.identity.approvals, signed + 1)
            await person.confirm(flow)
            try await assertRecovery(macs)
        }
    }

    /// An item that failed and one that only an update reads are no reason to wait with the key.
    func testAnUnfinishedItemStandsInNobodysWay() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], person = person(a)
        insert(try await b.item(Mac.id("fails"), [(b, 1)], "SYNTHETIC-FAILS"))
        insert(try await b.sealed(b.version(Mac.id("newer"), [(b, 2)], content: Data("synthetic".utf8), contentFormat: 2)))
        try a.fail(Mac.id("fails"))
        try await a.coordinator.refresh()
        let isApplied = await a.coordinator.isApplied
        XCTAssertFalse(isApplied)
        let flow = try person.begin(person.creation)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing, "\(String(describing: flow.failure))")
        await person.confirm(flow)
        XCTAssertEqual(flow.phase, .ended(.done))
        try a.repair(Mac.id("fails"))
        try await assertRecovery(macs)
    }

    // MARK: Another library

    /// A binding that begins after one that ended has nothing of its key: neither its envelopes nor what was unsaved there.
    func testANewBindingHasNothingOfTheLastKey() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], person = person(b)
        try await self.person(a).carryOut(self.person(a).creation)
        try await a.rotate()
        try await assertRecovery(macs)
        try await person.leaveUnsaved(person.replacement)
        try await assertRecovery(macs)
        let keys: Set<SyncStateKey> = [.recoveryEnvelope, .goneRecoveryEnvelopes, .pendingRecoveryKey]
        XCTAssertEqual(try b.stateKeys.intersection(keys), keys)
        // It still shows a key when the other one removes it.
        let flow = try await person.begin(person.replacement)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing)
        try await a.coordinator.refresh()
        try await remove(b, by: a, recoveryKey: .clear)
        _ = try? await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncBinding()?.state, .removed)
        await person.confirm(flow)
        XCTAssertEqual(flow.phase, .ended(.noLongerApplies), "\(String(describing: flow.failure))")
        let refused = try person.begin(person.creation)
        await person.proceed(refused)
        XCTAssertEqual(refused.phase, .ended(.noLongerApplies))
        XCTAssertThrowsError(try b.vault.makeSyncRecoveryKey())

        await b.coordinator.stop()
        _ = try b.vault.beginSyncBinding(libraryID: Mac.id("next library"), userRecordName: Mac.account)
        XCTAssertEqual(try b.stateKeys.intersection(keys), [])
        try await assertRecovery([a])
    }
}
