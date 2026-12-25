import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A Remove that replaces the recovery key: it runs in the flow that shows the new one, and ends with it.
extension SyncRemovalTests {
    private struct Start {
        let a: SyncServicesMac
        let macs: [Mac]
        let target: SyncDigest
        /// The statement that set the key.
        let key: SyncDigest
    }

    /// Macs of these names, of which one has set the key. A removes the third.
    private func launched(_ names: [String] = ["A", "B", "C"], keyOf setter: Int = 1) async throws -> Start {
        try await closeServices()
        try await startOver()
        let macs = try await synced(names), key = try await macs[setter].changeKey(.set).digest
        return Start(a: try await launch(on: macs[0]), macs: macs, target: try macs[2].admission, key: key)
    }

    private func begin(_ start: Start) throws -> SyncRecoveryKeyFlow {
        let change = try removal(start.a).replacing(start.key, removing: start.target, exposure: .lostOrOutOfControl)
        return try XCTUnwrap(start.a.devices.syncRecoveryKeys?.begin(change))
    }

    // MARK: The way it goes

    /// One authentication for both, and the new key is shown once the Mac is off the list.
    func testItReplacesTheKey() async throws {
        let start = try await launched(), a = start.a, review = try await removal(a).review(start.target)
        XCTAssertEqual(review.recoveryKey, .stays(start.key))
        let flow = try begin(start)
        await flow.proceed()
        XCTAssertEqual(flow.phase, .showing, "\(String(describing: flow.failure))")
        let text = try XCTUnwrap(flow.recoveryKey), state = try await chain(a).state
        XCTAssertEqual(state.recoveryKey?.publicKeys, try BackupRecoveryKey(parsing: text).syncKey(for: Mac.libraryID).publicKeys)
        XCTAssertEqual(state.recoveryKey?.setter, try a.mac.admission)
        try await assertItIsRemoved(start.target, by: a)
        flow.confirmation = String(text.suffix(4))
        await flow.confirm()
        XCTAssertEqual(flow.phase, .ended(.done))
        try await until("it is saved") { a.status?.recoveryKey?.isUnsaved == false }
        assertOnePrompt(a)
    }

    /// The Rotate that a pending Leave needs goes first, at once. If it clears the key, because the Mac that left had set it,
    /// there is none to replace.
    func testAPendingLeaveBeforeANewKey() async throws {
        for hasSetIt in [false, true] {
            let start = try await launched(["A", "B", "C", "D"], keyOf: hasSetIt ? 3 : 1), a = start.a, d = start.macs[3]
            // It names a head that nobody has, so its Rotate would wait for ten minutes.
            try await d.leave(naming: d.signedHead(1_000))
            a.devices.screenDidUnlockOrWake()
            try await until("the Leave is here") { try await self.chain(a).state.pendingLeaves.count == 1 }
            let flow = try begin(start), name = "set by the one that left: \(hasSetIt)"
            await flow.proceed()
            XCTAssertEqual(flow.phase, hasSetIt ? .ended(.noLongerApplies) : .showing, name)
            flow.end()
            try await assertItIsRemoved(start.target, by: a, saying: hasSetIt ? [start.target: .removedWithoutNewKey(isKeySet: false)] : [:], name)
            let kinds = try await chain(a).path.suffix(3).map(\.kind)
            XCTAssertEqual(kinds, [.leave, .rotate, .remove], name)
            assertOnePrompt(a, name)
        }
    }

    // MARK: Without the new key

    private enum Event: CaseIterable { case targetReplaces, anotherReplaces, anotherRemovesIt, anotherIsFaster }

    /// While it is on its way, the key that was to be replaced goes, or the Mac itself does. The new key is dropped and never
    /// shown, the Mac is removed all the same, and the person hears whether a key is set.
    func testItGoesOnWithoutTheNewKey() async throws {
        for event in Event.allCases {
            let start = try await launched(), a = start.a, b = start.macs[1], target = start.target, name = "\(event)"
            let flow = try begin(start), hold = a.hold(.send, at: .request), task = Task { await flow.proceed() }
            await hold.reached()
            switch event {
            case .targetReplaces: try await start.macs[2].changeKey(.replace, seed: 6)
            case .anotherReplaces: try await b.changeKey(.replace, seed: 6)
            case .anotherRemovesIt: try await b.changeKey(.remove)
            case .anotherIsFaster: try await b.remove(SyncRemovalOrder(target: target, exposure: .lostOrOutOfControl))
            }
            await hold.release()
            await task.value
            XCTAssertEqual(flow.phase, .ended(.noLongerApplies), name)
            XCTAssertNil(flow.recoveryKey, name)
            let isKeySet = [.anotherReplaces, .anotherIsFaster].contains(event)
            let said: [SyncDigest: SyncRemovalState] = [target: .removedWithoutNewKey(isKeySet: isKeySet)]
            try await assertItIsRemoved(target, by: a, saying: said, name)
            try await assertKeyChange(event == .targetReplaces ? .clear : .keep, a, name)
            let key = try await chain(a).state.recoveryKey
            XCTAssertEqual(key?.setter, isKeySet ? try b.admission : nil, name)
            XCTAssertNil(try a.mac.stored, name)
            assertOnePrompt(a, name)
            // It is said until the person has read it.
            a.devices.screenDidUnlockOrWake()
            await settle(a)
            let removal = try removal(a)
            XCTAssertEqual(removal.states, said, name)
            removal.dismiss(target)
            XCTAssertEqual(removal.states, [:], name)
        }
    }

    /// The gate closes while the Mac is removed without the new key. It goes on, and what is to be said about the key is not lost.
    func testAClosedGateWithoutTheNewKey() async throws {
        for isSaved in [false, true] {
            let start = try await launched(), a = start.a, flow = try begin(start), first = a.hold(.send, at: .request)
            let task = Task { await flow.proceed() }
            await first.reached()
            try await start.macs[1].changeKey(.replace, seed: 6)
            let second = a.hold(.send, at: isSaved ? .reply : .request)
            await first.release()
            await task.value
            await second.reached()
            a.mac.backend.signalAccountChange()
            try await assertItIsRemoved(start.target, by: a, saying: [start.target: .removedWithoutNewKey(isKeySet: true)], "saved: \(isSaved)")
            assertOnePrompt(a)
        }
    }

    /// It goes on without the new key, and another Mac is faster then. What is to be said about the key is not lost.
    func testAnotherIsFasterWithoutTheNewKey() async throws {
        let start = try await launched(), a = start.a, b = start.macs[1], target = start.target
        let flow = try begin(start), first = a.hold(.send, at: .request), task = Task { await flow.proceed() }
        await first.reached()
        try await b.changeKey(.replace, seed: 6)
        let second = a.hold(.send, at: .request)
        await first.release()
        await task.value
        await second.reached()
        try await b.remove(SyncRemovalOrder(target: target, exposure: .lostOrOutOfControl))
        await second.release()
        try await assertItIsRemoved(target, by: a, saying: [target: .removedWithoutNewKey(isKeySet: true)])
        await settle(a)
        XCTAssertEqual(try removal(a).states, [target: .removedWithoutNewKey(isKeySet: true)])
        assertOnePrompt(a)
    }

    // MARK: Without the Remove

    /// Before the person has consented nothing goes on by itself: the key is another one by then, they decline, a branch is to
    /// be chosen first, or it is the target's own.
    func testWhatBeginsNoReplacement() async throws {
        var start = try await launched(), a = start.a
        try await start.macs[1].changeKey(.replace, seed: 6)
        a.devices.screenDidUnlockOrWake()
        try await until("the other key is here") { try await self.recoveryKey(a) != start.key }
        try await assertItDoesNotBegin(start, .ended(.noLongerApplies), "another key")

        start = try await launched(keyOf: 2)
        try await assertItDoesNotBegin(start, .ended(.noLongerApplies), "the target's own")

        start = try await launched()
        start.a.script.authenticationResults = [.cancelled]
        try await assertItDoesNotBegin(start, .ended(.cancelled), asks: 1, "declined")

        start = try await launched()
        a = start.a
        let d = try mac("D"), b = start.macs[1], c = start.macs[2]
        _ = try await fork(b, { try await b.add(d) }, { try await c.rotate() })
        a.devices.screenDidUnlockOrWake()
        try await until("the fork is here") { a.status?.freeze == .fork }
        let flow = try await assertItDoesNotBegin(start, .ready, "a fork")
        XCTAssertEqual(flow.failure as? SyncRemovalObstacle, .forkOpen)
        flow.end()
    }

    @discardableResult
    private func assertItDoesNotBegin(_ start: Start, _ phase: SyncRecoveryKeyFlow.Phase, asks count: Int = 0, _ message: String,
                                      line: UInt = #line) async throws -> SyncRecoveryKeyFlow {
        let flow = try begin(start), before = statements
        await flow.proceed()
        XCTAssertEqual(flow.phase, phase, message, line: line)
        await settle(start.a)
        XCTAssertEqual(start.a.script.authenticationReasons.count, count, message, line: line)
        XCTAssertEqual(try removal(start.a).states, [:], message, line: line)
        XCTAssertEqual(statements, before, message, line: line)
        return flow
    }

    /// The answer is lost, and the window closes. Nothing sends it any more, also after a relaunch, and nobody is removed
    /// without the key. If CloudKit has it after all, its key is unsaved.
    func testAFlowThatEndsRemovesNobody() async throws {
        for isSaved in [false, true] {
            let start = try await launched(), a = start.a, target = start.target, name = "saved: \(isSaved)"
            a.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: isSaved) : nil }
            let flow = try begin(start)
            await flow.proceed()
            XCTAssertEqual(flow.phase, .unfinished, name)
            a.mac.vault.endManagementSession()
            await a.devices.managementSessionEnded()
            XCTAssertEqual(flow.phase, .ended(.closed), name)
            XCTAssertNil(a.devices.syncRecoveryKeys?.open, name)
            a.log.onSend(nil)
            if isSaved {
                a.devices.screenDidUnlockOrWake()
                try await assertItIsRemoved(target, by: a, name)
                try await until("it says so: \(name)") { a.status?.recoveryKey?.isUnsaved == true }
            } else {
                let before = statements
                try await launchAgain(a)
                try await rest(a, "it has read: \(name)", made: 2)
                let isMember = try await chain(a).state.isMember(target)
                XCTAssertTrue(isMember, name)
                XCTAssertEqual(statements, before, name)
                XCTAssertEqual(try removal(a).states, [:], name)
            }
            assertOnePrompt(a, name)
        }
    }

    /// The App quits while the request is out, and the new key goes with it. The next launch sends nothing and removes nobody
    /// without the key: it says that this was not done, until the person has read it. If CloudKit has the statement, the Mac is
    /// removed, and its key is unsaved.
    func testAQuitDuringAReplacement() async throws {
        for isSaved in [false, true] {
            let start = try await launched(), a = start.a, target = start.target, name = "saved: \(isSaved)"
            let flow = try begin(start), hold = a.hold(.send, at: isSaved ? .reply : .request), task = Task { await flow.proceed() }
            await hold.reached()
            XCTAssertEqual(try removal(a).states, [:], "its flow says how it goes: \(name)")
            let before = statements
            await a.quit()
            await task.value
            try await launchAgain(a)
            if isSaved {
                try await assertItIsRemoved(target, by: a, name)
                try await until("it says so: \(name)") { a.status?.recoveryKey?.isUnsaved == true }
            } else {
                try await rest(a, "it has read: \(name)", made: 2) { a.status?.hasFetched == true }
                await settle(a)
                let removal = try removal(a), isMember = try await chain(a).state.isMember(target)
                XCTAssertTrue(isMember, name)
                XCTAssertEqual(statements, before, name)
                XCTAssertEqual(removal.states, [target: .failed(.interrupted)], name)
                removal.dismiss(target)
                XCTAssertEqual(removal.states, [:], name)
            }
            XCTAssertEqual(try a.mac.vault.syncRemovalOrders(), [], name)
            assertOnePrompt(a, name)
        }
    }
}
