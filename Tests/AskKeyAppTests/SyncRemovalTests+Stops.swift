import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A Remove that fails is over, and nothing sends it any more. One that was interrupted goes on.
extension SyncRemovalTests {
    private enum Next: CaseIterable { case fetch, statement, relaunch }

    // MARK: Failed

    /// The answer is lost. The person is told at once, and whatever this Mac does next sends nothing of it. If CloudKit has it
    /// after all, the Mac is removed. If not, it stays stored until another statement has taken its place.
    func testAFailureIsTheEnd() async throws {
        for isSaved in [false, true] {
            for next in Next.allCases {
                try await closeServices()
                try await startOver()
                let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
                let name = "\(next), saved: \(isSaved)", removal = try removal(a), before = statements
                a.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: isSaved) : nil }
                try await removal.remove(target, exposure: .lostOrOutOfControl)
                try await until("it is told: \(name)") { removal.states[target] == .failed(.failed(.timedOut)) }
                let failed = try SyncStatement(bytes: XCTUnwrap(try a.mac.stored)), isGivenUp = try isGivenUp(a)
                XCTAssertEqual(isGivenUp, true, name)
                XCTAssertEqual(statements.count, before.count + (isSaved ? 1 : 0), name)
                a.log.onSend(nil)
                switch next {
                case .fetch: a.devices.screenDidUnlockOrWake()
                case .statement:
                    let vault = a.mac.vault
                    _ = try await a.sync.withCoordinator { try await $0.append { try $0.draft(for: .rotate, in: vault) } }
                case .relaunch: try await launchAgain(a)
                }
                if isSaved {
                    try await until("it is removed: \(name)") { try await !self.chain(a).state.isMember(target) && self.removal(a).states.isEmpty }
                } else {
                    await settle(a)
                    try await rest(a, "it has read: \(name)", made: next == .relaunch ? 2 : 1)
                    XCTAssertEqual(try a.mac.stored, next == .statement ? nil : failed.bytes, name)
                    XCTAssertFalse(statements.contains(failed.recordName.text), name)
                    let isMember = try await chain(a).state.isMember(target)
                    XCTAssertTrue(isMember, name)
                    if next != .relaunch {
                        XCTAssertEqual(removal.states, [target: .failed(.failed(.timedOut))], "until it was read: \(name)")
                        removal.dismiss(target)
                    }
                    XCTAssertEqual(try self.removal(a).states, [:], name)
                    // Another try is a new one.
                    try await self.removal(a).remove(target, exposure: .replacedOrReset)
                    try await assertItIsRemoved(target, by: a, exposure: .replacedOrReset, name)
                }
                assertAuthenticated(a, isSaved ? 1 : 2, name)
            }
        }
    }

    private func assertAuthenticated(_ a: SyncServicesMac, _ count: Int, _ message: String, line: UInt = #line) {
        XCTAssertEqual(a.script.authenticationReasons.count, count, message, line: line)
    }

    private func isGivenUp(_ a: SyncServicesMac) throws -> Bool? { try a.mac.vault.store.readSyncTables { try $0.pendingAppend()?.isGivenUp } }

    /// Without a connection it fails at once, before or after it was signed, and nothing goes once there is one again.
    func testWithoutAConnection() async throws {
        for isSigned in [false, true] {
            try await closeServices()
            try await startOver()
            let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
            let removal = try removal(a), before = statements
            if isSigned {
                a.log.onSend { [log = a.log] _ in
                    log.fetchError = .networkUnavailable
                    return .init(error: .networkUnavailable, isSaved: false)
                }
            } else { a.log.fetchError = .networkUnavailable }
            try await removal.remove(target, exposure: .lostOrOutOfControl)
            try await until("it is told") { removal.states[target] == .failed(.failed(.networkUnavailable)) }
            XCTAssertEqual(try isGivenUp(a), isSigned ? true : nil)
            a.log.fetchError = nil
            a.log.onSend(nil)
            a.mac.clock.advance(by: 60)
            a.devices.screenDidUnlockOrWake()
            try await rest(a, "it has synced") { a.status?.fetchFailure == nil }
            XCTAssertEqual(statements, before)
            XCTAssertEqual(removal.states, [target: .failed(.failed(.networkUnavailable))])
        }
    }

    // MARK: Interrupted

    /// The App quits while the request is out. The next launch goes on with the same statement, or with a new one if another
    /// Mac's came first, and asks nobody.
    func testARelaunchFinishesIt() async throws {
        for isSaved in [false, true] {
            for isOvertaken in [false, true] {
                try await closeServices()
                try await startOver()
                let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
                let name = "saved: \(isSaved), overtaken: \(isOvertaken)"
                try await macs[1].changeKey(.set)
                a.devices.screenDidUnlockOrWake()
                try await until("A has the key") { try await self.chain(a).state.recoveryKey != nil }
                let hold = a.hold(.send, at: isSaved ? .reply : .request)
                try await removal(a).remove(target, exposure: .lostOrOutOfControl, clearing: recoveryKey(a))
                await hold.reached()
                await a.quit()
                XCTAssertNotNil(try a.mac.stored, name)
                XCTAssertNil(try isGivenUp(a), name)
                if isOvertaken {
                    try await macs[1].coordinator.refresh()
                    try await macs[1].rotate()
                }
                a.mac.vault.endManagementSession()
                await a.launch()
                try await assertItIsRemoved(target, by: a, name)
                let state = try await chain(a).state
                XCTAssertNil(state.recoveryKey, "the choice counts: \(name)")
                assertOnePrompt(a, name)
            }
        }
    }

    /// Until the first fetch has ended, the list says that it runs. A failure after that is told, and is the end.
    func testARelaunchThatFails() async throws {
        let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
        let hold = a.hold(.send, at: .request)
        try await removal(a).remove(target, exposure: .lostOrOutOfControl)
        await hold.reached()
        await a.quit()
        let stored = try SyncStatement(bytes: XCTUnwrap(try a.mac.stored))
        var fetch: InMemorySyncTransport.Hold?
        a.prepare { _ in fetch = a.hold(.fetch) }
        await a.launch()
        await fetch?.reached()
        try await until("it runs") { try self.removal(a).states == [target: .running] }
        a.log.onSend { $0.hasStatement ? .init(error: .other, isSaved: false) : nil }
        await fetch?.release()
        try await until("it is told") { try self.removal(a).states == [target: .failed(.failed(.other))] }
        a.log.onSend(nil)
        a.devices.screenDidUnlockOrWake()
        await settle(a)
        XCTAssertFalse(statements.contains(stored.recordName.text))
        // Another member's statement takes its place.
        try await macs[1].rotate()
        a.devices.screenDidUnlockOrWake()
        try await until("it is let go") { try a.mac.stored == nil }
        XCTAssertFalse(statements.contains(stored.recordName.text))
    }

    /// The App goes on with it after a relaunch, and there is no connection yet, or CloudKit asks for a wait. Nobody is there to
    /// try again, so it goes on waiting, and no other statement takes its place. The next complete fetch goes on with it.
    func testARelaunchWithoutAConnection() async throws {
        for error in [SyncTransportError.networkUnavailable, .timedOut, .rateLimited(retryAfter: 120)] {
            try await closeServices()
            try await startOver()
            let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
            let hold = a.hold(.send, at: .request), name = "\(error)", vault = a.mac.vault
            try await removal(a).remove(target, exposure: .lostOrOutOfControl)
            await hold.reached()
            await a.quit()
            let stored = try a.mac.stored, tries = SyncReadCount()
            a.log.onSend { batch in
                guard batch.hasStatement else { return nil }
                _ = tries.next()
                return .init(error: error, isSaved: false)
            }
            await a.launch()
            try await until("it has tried: \(name)") { tries.count == 1 && a.status?.hasFetched == true }
            await settle(a)
            XCTAssertEqual(try removal(a).states, [target: .running], name)
            do {
                _ = try await a.sync.withCoordinator { try await $0.append { try $0.draft(for: .rotate, in: vault) } }
                XCTFail("another one took its place: \(name)")
            } catch let other as SyncTransportError { XCTAssertEqual(other, error, name) }
            XCTAssertEqual(try a.mac.stored, stored, name)
            XCTAssertNil(try isGivenUp(a), name)
            a.log.onSend(nil)
            a.mac.clock.advance(by: 180)
            a.devices.screenDidUnlockOrWake()
            try await assertItIsRemoved(target, by: a, name)
            assertOnePrompt(a, name)
        }
    }

    private enum Moment: CaseIterable { case waiting, reading, stored }

    /// The gate closes and opens again while it waits for its turn, before anything was stored, or while the request is out. It
    /// goes on by itself.
    func testAClosedGateDoesNotEndIt() async throws {
        for moment in Moment.allCases {
            try await closeServices()
            try await startOver()
            let macs = try await synced(["A", "B", "C"]), a = try await launch(on: macs[0]), target = try macs[2].admission
            let hold = moment == .stored ? a.hold(.send, at: .request) : a.hold(.fetch)
            if moment == .waiting {
                a.devices.screenDidUnlockOrWake()
                await hold.reached()
            }
            try await removal(a).remove(target, exposure: .lostOrOutOfControl)
            if moment == .waiting {
                let coordinator = a.sync.running?.coordinator
                try await until("it waits") { await coordinator?.waiting.isEmpty == false }
            } else { await hold.reached() }
            a.mac.backend.signalAccountChange()
            try await assertItIsRemoved(target, by: a, "\(moment)")
            assertOnePrompt(a)
        }
    }

    /// The first fetch after a launch may take minutes. What is stored is enough to choose by, and changes with nothing of it.
    func testBeforeTheFirstFetchHasEnded() async throws {
        let macs = try await synced(["A", "B", "C"]), target = try macs[2].admission, key = try await macs[1].changeKey(.set).digest
        try await assertSame(macs)
        let a = services(on: macs[0]), rows = try macs[0].keptRows
        var fetch: InMemorySyncTransport.Hold?
        a.prepare { _ in fetch = a.hold(.fetch) }
        await a.launch()
        await fetch?.reached()
        let pass = await a.sync.running?.coordinator.pass
        XCTAssertNil(pass)
        let removal = try removal(a), review = try await removal.review(target)
        XCTAssertEqual(review, SyncRemovalReview(target: .init(admission: target, name: "C"), added: [], recoveryKey: .stays(key), lastMember: nil))
        await assertThrows(SyncRemovalObstacle.notMember) { try await removal.review(macs[0].admission) }
        XCTAssertEqual(try macs[0].keptRows, rows)
        try await removal.remove(target, exposure: .lostOrOutOfControl, clearing: key)
        XCTAssertEqual(removal.states, [target: .running])
        await fetch?.release()
        try await assertItIsRemoved(target, by: a)
        try await assertKeyChange(.clear, a, "as chosen")
    }

    /// Whatever else is appended first, one that was interrupted is not lost to it.
    func testAnotherStatementFinishesItFirst() async throws {
        for isRemove in [false, true] {
            try await startOver()
            let macs = try await synced(["A", "B", "C", "D"]), a = macs[0], target = try macs[2].admission, coordinator = a.coordinator!
            let hold = a.transport.holdNext(.send, at: .request)
            let removing = Task { try await coordinator.remove(SyncRemovalOrder(target: target, exposure: .lostOrOutOfControl)) }
            await hold.reached()
            try await a.relaunch()
            await assertThrows(SyncRemovalInterrupted()) { try await removing.value }
            try await macs[1].rotate()
            let other = try macs[3].admission
            if isRemove {
                try await a.coordinator.remove(SyncRemovalOrder(target: other, exposure: .replacedOrReset))
            } else { try await a.rotate() }
            let tail = try await a.pass.chain.path.suffix(3).map(\.kind), state = try await a.pass.chain.state
            XCTAssertEqual(tail, [.rotate, .remove, isRemove ? .remove : .rotate])
            XCTAssertEqual([state.isMember(target), state.isMember(other)], [false, !isRemove])
        }
    }
}
