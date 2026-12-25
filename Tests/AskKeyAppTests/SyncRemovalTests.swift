import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Removing another Mac (credential-sync spec → Membership statements → Appending; Removal, leaving, erase and reset). A
/// runs the App's device services over a fake backend, and the others their coordinators, all on one in-memory server.
/// What stops a Remove is in `SyncRemovalTests+Stops.swift`, and one that replaces the recovery key in
/// `SyncRemovalTests+RecoveryKey.swift`. Synthetic values only.
final class SyncRemovalTests: SyncServicesTestCase {
    func removal(_ a: SyncServicesMac) throws -> SyncRemoval { try XCTUnwrap(a.devices.syncRemoval) }

    /// The Removes on the chain that A follows, each with its target.
    func removes(_ a: SyncServicesMac) async throws -> [SyncStatement] { try await chain(a).path.filter { $0.kind == .remove } }

    /// `target` is off the list, by one Remove, and nothing but `states` is said about it any more.
    func assertItIsRemoved(_ target: SyncDigest, by a: SyncServicesMac, exposure: SyncStatement.Exposure = .lostOrOutOfControl,
                           saying states: [SyncDigest: SyncRemovalState] = [:], _ message: String = "", line: UInt = #line) async throws {
        try await until("it is removed: \(message)", line: line) {
            try await !self.chain(a).state.isMember(target) && self.removal(a).states == states
        }
        let removes = try await removes(a).filter { $0.removes(target) }
        XCTAssertEqual(removes.count, 1, message, line: line)
        guard case .remove(_, exposure, _, _, _)? = removes.first?.body else { return XCTFail("another answer: \(message)", line: line) }
    }

    /// The statement that set the key which A knows.
    func recoveryKey(_ a: SyncServicesMac) async throws -> SyncDigest? { try await chain(a).state.recoveryKey?.statement }

    func assertOnePrompt(_ a: SyncServicesMac, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(a.script.authenticationReasons, [ManagementAuthenticationAction.removeSyncMac.reasonKey], message, line: line)
    }

    // MARK: The way it goes

    /// One authentication, and it runs by itself. The removed Mac learns of it with its next fetch and keeps what it has.
    func testARemove() async throws {
        let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), b = macs[1], c = macs[2]
        let removal = try removal(a), target = try c.admission, kept = try c.keptRows
        let review = try await removal.review(target)
        XCTAssertEqual(review, SyncRemovalReview(target: .init(admission: target, name: "C"), added: [], recoveryKey: .notSet, lastMember: nil))
        let hold = a.hold(.send)
        try await removal.remove(target, exposure: .lostOrOutOfControl)
        XCTAssertEqual(removal.states, [target: .running])
        await hold.reached()
        // A second confirmation while it runs is the same one.
        try await removal.remove(target, exposure: .replacedOrReset)
        await hold.release()
        try await assertItIsRemoved(target, by: a)
        assertOnePrompt(a)
        XCTAssertNil(try a.mac.stored)

        // Offline until now, C stops with its first fetch, and sends nothing any more.
        try? await c.coordinator.refresh()
        XCTAssertEqual(try c.vault.syncBinding()?.state, .removed)
        XCTAssertEqual(try c.keptRows, kept)
        let names = server.records(in: Mac.libraryID).map(\.name)
        _ = try c.vault.createTextCredential(.init(name: "SYNTHETIC-LATER", value: "synthetic-value"), using: .accepted)
        _ = try? await c.coordinator.sendBatch()
        XCTAssertEqual(server.records(in: Mac.libraryID).map(\.name), names)
        // It names the Mac that removed it, also after a relaunch.
        await c.coordinator.stop()
        let services = self.services(on: c)
        for _ in 0..<2 {
            await services.launch()
            try await until("it says that it was removed") { services.state == .ended(.removed) }
            let list = try c.vault.syncMemberList(), entry = list.entries.first { $0.admission == target }
            guard case .removed(let remover)? = entry?.departure else { return XCTFail("nobody removed it") }
            XCTAssertEqual(list.name(of: remover), "A")
            await services.quit()
        }
        // The others go on, and hear that what C could read is to be changed.
        try await b.sync()
        XCTAssertEqual(Set(try b.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name)), ["SYNTHETIC-A", "SYNTHETIC-B", "SYNTHETIC-C"])
        await assertThrows(SyncRemovalObstacle.notMember) { try await removal.review(target) }
    }

    /// Nothing happens without the person: a prompt that was not answered, a closed session, and this Mac itself.
    func testWhatDoesNotBegin() async throws {
        let macs = try await synced(["A", "B"]), a = try await launch(on: macs[0]), removal = try removal(a), target = try macs[1].admission
        let own = try macs[0].admission, before = statements
        await assertThrows(SyncRemovalObstacle.notMember) { try await removal.remove(own, exposure: .replacedOrReset) }
        XCTAssertEqual(a.script.authenticationReasons, [])
        a.script.authenticationResults = [.cancelled, .failed]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await removal.remove(target, exposure: .replacedOrReset) }
        await assertThrows(DeviceIdentityError.authenticationFailed) { try await removal.remove(target, exposure: .replacedOrReset) }
        a.mac.vault.endManagementSession()
        do {
            try await removal.remove(target, exposure: .replacedOrReset)
            XCTFail("it began without a session")
        } catch {}
        await settle(a)
        XCTAssertEqual(removal.states, [:])
        XCTAssertNil(try a.mac.stored)
        XCTAssertEqual(statements, before)
    }

    // MARK: What it says before

    /// B added D and A added B and C. For each target: whom it added, what becomes of the recovery key, and what the last
    /// member is left with.
    func testTheReview() async throws {
        let macs = try await synced(["A", "B", "C"]), b = macs[1], d = try mac("D")
        try await b.add(d)
        try await d.join(addedBy: b)
        let a = try await launch(on: macs[0]), removal = try removal(a)
        func added(_ mac: Mac) async throws -> [String] { try await removal.review(mac.admission).added.map(\.name) }
        var names = try await added(b)
        XCTAssertEqual(names, ["D"])
        names = try await added(d)
        XCTAssertEqual(names, [])
        let c = try await launch(on: macs[2]), ofA = try await XCTUnwrap(c.devices.syncRemoval).review(macs[0].admission)
        XCTAssertEqual(ofA.added.map(\.name), ["B"], "without the Mac that removes")

        for (setter, last) in [(nil, .withoutRecoveryKey), (0, .withRecoveryKey), (1, .withoutRecoveryKey)] as [(Int?, SyncLastMember)] {
            try await closeServices()
            try await startOver()
            let macs = try await synced(["A", "B"])
            var key = SyncRemovalReview.RecoveryKey.notSet
            if let setter {
                let statement = try await macs[setter].changeKey(.set)
                key = setter == 0 ? .stays(statement.digest) : .goes
            }
            let a = try await launch(on: macs[0]), review = try await self.removal(a).review(macs[1].admission)
            XCTAssertEqual(review.recoveryKey, key, "\(String(describing: setter))")
            XCTAssertEqual(review.lastMember, last, "\(String(describing: setter))")
        }
    }

    // MARK: The recovery key

    /// The key that the target has set is always cleared, and any other one as the person chose. Without one nothing is.
    func testEachChoiceForTheRecoveryKey() async throws {
        for setter in [nil, 0, 1, 2] as [Int?] {
            for clears in [false, true] {
                try await closeServices()
                try await startOver()
                let macs = try await synced(["A", "B", "C"]), name = "\(setter.map { macs[$0].name } ?? "nobody"), clears: \(clears)"
                if let setter { try await macs[setter].changeKey(.set) }
                let a = try await launch(on: macs[0]), target = try macs[2].admission
                try await removal(a).remove(target, exposure: .replacedOrReset, clearing: clears ? recoveryKey(a) : nil)
                try await assertItIsRemoved(target, by: a, exposure: .replacedOrReset, name)
                try await assertKeyChange(setter != nil && (clears || setter == 2) ? .clear : .keep, a, name)
                let state = try await chain(a).state
                XCTAssertEqual(state.recoveryKey != nil, setter != nil && !clears && setter != 2, name)
            }
        }
    }

    func assertKeyChange(_ expected: SyncStatement.RecoveryKeyChange, _ a: SyncServicesMac, _ message: String,
                                 line: UInt = #line) async throws {
        guard case .remove(_, _, _, _, let change)? = try await removes(a).last?.body else { return XCTFail("no Remove: \(message)", line: line) }
        XCTAssertEqual(change, expected, message, line: line)
    }

    /// The target changes the key while the Remove is on its way. The next try takes what the chain then demands, and never
    /// fails over it.
    func testTheTargetChangesTheKeyMeanwhile() async throws {
        let cases: [(Mac.KeyChange, SyncStatement.RecoveryKeyChange)] = [(.set, .clear), (.replace, .clear), (.remove, .keep)]
        for (change, expected) in cases {
            for clears in [false, true] {
                try await closeServices()
                try await startOver()
                let macs = try await synced(["A", "B", "C"]), c = macs[2], target = try c.admission, name = "\(change), clears: \(clears)"
                if change != .set { try await macs[1].changeKey(.set) }
                try await c.coordinator.refresh()
                let a = try await launch(on: macs[0]), hold = a.hold(.send, at: .request)
                try await removal(a).remove(target, exposure: .lostOrOutOfControl, clearing: clears ? recoveryKey(a) : nil)
                await hold.reached()
                try await c.changeKey(change, seed: 6)
                await hold.release()
                try await assertItIsRemoved(target, by: a, name)
                try await assertKeyChange(expected, a, name)
                assertOnePrompt(a, name)
            }
        }
    }

    /// Another member replaces the key that the person chose to clear, while the Remove is on its way. The new one stays.
    func testAnotherKeyThanTheOneToClear() async throws {
        let macs = try await synced(["A", "B", "C"]), target = try macs[2].admission
        try await macs[1].changeKey(.set)
        let a = try await launch(on: macs[0]), hold = a.hold(.send, at: .request)
        try await removal(a).remove(target, exposure: .lostOrOutOfControl, clearing: recoveryKey(a))
        await hold.reached()
        let new = try await macs[1].changeKey(.replace, seed: 6)
        await hold.release()
        try await assertItIsRemoved(target, by: a)
        try await assertKeyChange(.keep, a, "the new key")
        let key = try await recoveryKey(a)
        XCTAssertEqual(key, new.digest)
    }

    // MARK: Among other statements

    /// Two Macs remove each other at once. The one whose statement came first stays.
    func testTwoMacsThatRemoveEachOther() async throws {
        let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), b = macs[1], own = try a.mac.admission
        let removal = try removal(a), hold = a.hold(.send, at: .request)
        try await removal.remove(b.admission, exposure: .lostOrOutOfControl)
        await hold.reached()
        try await b.coordinator.remove(SyncRemovalOrder(target: own, exposure: .lostOrOutOfControl))
        await hold.release()
        try await until("A has stopped") { a.state == .ended(.removed) }
        try await until("nothing is said about B") { removal.states.isEmpty }
        try await macs[2].coordinator.refresh()
        let state = try await macs[2].pass.chain.state
        XCTAssertEqual([state.isMember(own), state.isMember(try b.admission)], [false, true])
    }

    /// Another member removes the same Mac first, so this one ends without a statement of its own.
    func testAnotherMacIsFaster() async throws {
        let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
        let hold = a.hold(.send, at: .request)
        try await removal(a).remove(target, exposure: .lostOrOutOfControl)
        await hold.reached()
        try await macs[1].coordinator.remove(SyncRemovalOrder(target: target, exposure: .replacedOrReset))
        await hold.release()
        try await assertItIsRemoved(target, by: a, exposure: .replacedOrReset)
        XCTAssertEqual(statements.count, 4)
        XCTAssertNil(try a.mac.stored)
    }

    /// The Rotate that a pending Leave needs goes first, at once: it waits neither for the head that the Leave names nor ten
    /// minutes for it.
    func testWhileALeaveIsPending() async throws {
        let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), c = macs[2], target = try macs[1].admission
        try await c.leave(naming: c.signedHead(1_000))
        a.devices.screenDidUnlockOrWake()
        try await until("the Leave is here") { try await self.chain(a).state.pendingLeaves.count == 1 }
        await assertThrows(SyncRemovalObstacle.notMember) { try await removal(a).review(c.admission) }
        let review = try await removal(a).review(target)
        XCTAssertEqual(review.lastMember, .withoutRecoveryKey)
        try await removal(a).remove(target, exposure: .lostOrOutOfControl)
        try await assertItIsRemoved(target, by: a)
        let kinds = try await chain(a).path.map(\.kind)
        XCTAssertEqual(kinds, [.found, .add, .add, .leave, .rotate, .remove])
    }

    /// A frozen Mac can still remove one. At an open fork the person has to choose first.
    func testOnAFrozenMac() async throws {
        let macs = try await synced(["A", "B", "C"]), target = try macs[2].admission
        insert(try await macs[1].head(1_000, at: 9, digest: Mac.digest("other")))
        let a = try await launch(on: macs[0])
        XCTAssertEqual(a.status?.freeze, .ahead)
        try await removal(a).remove(target, exposure: .lostOrOutOfControl)
        try await assertItIsRemoved(target, by: a)

        try await closeServices()
        try await startOver()
        let forked = try await synced(["A", "B", "C"]), d = try mac("D")
        _ = try await fork(forked[0], { try await forked[0].add(d) }, { try await forked[1].rotate() })
        let b = try await launch(on: forked[1]), before = statements, other = try forked[2].admission
        XCTAssertEqual(b.status?.freeze, .fork)
        await assertThrows(SyncRemovalObstacle.forkOpen) { try await removal(b).remove(other, exposure: .lostOrOutOfControl) }
        XCTAssertEqual(b.script.authenticationReasons, [])
        XCTAssertEqual(statements, before)
    }
}
