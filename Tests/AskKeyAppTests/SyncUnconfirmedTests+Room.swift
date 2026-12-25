import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What ends a call that runs, what goes next, and what is offered again when.
extension SyncUnconfirmedTests {
    private static let two = "SYNTHETIC-TWO"

    /// A turn of `mac` that has reached the transport, and that ends when it is cancelled.
    func sending(_ mac: Mac, at point: InMemorySyncTransport.Hold.Point = .request,
                 ignoringCancel: Bool = false) async -> (hold: InMemorySyncTransport.Hold, turn: Task<Bool, any Error>) {
        let hold = mac.transport.holdNext(.send, at: point, ignoringCancel: ignoringCancel), coordinator = mac.coordinator!
        let turn = Task { try await coordinator.sendBatch() }
        await hold.reached()
        return (hold, turn)
    }

    private func hasYielded(_ mac: Mac) async throws -> Bool {
        let running = await mac.coordinator.sending.running
        return try XCTUnwrap(running).hasYielded
    }

    // MARK: The same credential

    /// What a Hide or a deletion supersedes must not reach CloudKit if that can be helped: the send that has it ends,
    /// whatever its size, and what is stricter goes next, also when CloudKit had the other one already. Where the new
    /// content takes an asset, the Hide goes before it, with the content that CloudKit has confirmed.
    func testAHideEndsTheSendOfItsCredential() async throws {
        for (value, isSaved, deletes) in [("synthetic-second", false, false), ("synthetic-second", true, false), ("synthetic-second", true, true),
                                          (large(), false, false), (large(), true, false), (large(), false, true)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], what = "\(value.count), saved: \(isSaved), deletes: \(deletes)"
            try a.create(Self.one, permission: .allowed)
            try await assertSame(macs)
            let log = try await a.logged(), name = try name(a, Self.one)
            try a.change(Self.one, to: value)
            let (hold, turn) = await sending(a, at: isSaved ? .reply : .request)
            if deletes { try a.delete(Self.one) } else { try a.set(Self.one, .hidden) }
            await a.coordinator.noteChange()
            await hold.cancelled()
            let goesOn = try await turn.value
            XCTAssertTrue(goesOn, what)

            // The next one goes at once. If CloudKit had the other already, it meets that one, which so is confirmed.
            let count = isSaved ? 2 : 1
            for _ in 0..<count { _ = try await a.coordinator.sendBatch() }
            XCTAssertEqual(log.items, Array(repeating: [name], count: count + 1), what)
            try await b.coordinator.refresh()
            let isApart = value.count > 100
            let shown = deletes ? [] : ["\(Self.one) = \(isApart ? "synthetic-value" : value), hidden"]
            XCTAssertEqual(try b.shown, shown, what)
            try await a.send()
            XCTAssertEqual(log.items.count, count + (isApart && !deletes ? 2 : 1), what)
            try await assertSame(macs, deletes ? [] : ["\(Self.one) = \(value), hidden"], what)
        }
    }

    /// What was in the batch with the one that was taken back is small, so it still goes before an upload.
    func testTheRestOfTheBatchGoesBeforeAnUpload() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for name in [Self.one, Self.two, "SYNTHETIC-LARGE"] { try a.create(name, permission: .allowed) }
        try await assertSame(macs)
        let log = try await a.logged()
        for name in [Self.one, Self.two] { try a.change(name, to: "synthetic-second") }
        try a.change("SYNTHETIC-LARGE", to: large())
        let (hold, turn) = await sending(a)
        try a.set(Self.one, .hidden)
        await a.coordinator.noteChange()
        await hold.cancelled()
        _ = try await turn.value
        try await a.send()
        let small = try Set([name(a, Self.one), name(a, Self.two)])
        XCTAssertEqual(log.items.map(Set.init), [small, small, [try name(a, "SYNTHETIC-LARGE")]])
        XCTAssertEqual(log.items[1].first, try name(a, Self.one), "the Hide first")
        try await assertSame(macs)
    }

    /// The next call starts once the one that was ended has returned, and what the person does is stored meanwhile.
    func testTheNextSendWaitsForTheOneThatWasEnded() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        try a.create(Self.one, permission: .allowed)
        try await assertSame(macs)
        let log = try await a.logged(), coordinator = a.coordinator!
        try a.change(Self.one, to: "synthetic-second")
        let (hold, turn) = await sending(a, ignoringCancel: true)
        try a.set(Self.one, .hidden)
        await coordinator.noteChange()
        await hold.cancelled()
        let next = Task { try await coordinator.sendBatch() }
        try await until("the next one waits") { await !coordinator.waiting.isEmpty }
        try a.create(Self.two)
        XCTAssertEqual(log.batches.count, 1)
        await hold.release()
        _ = try await (turn.value, next.value)
        XCTAssertEqual(log.batches.count, 2)
        try await assertSame(macs, ["\(Self.one) = synthetic-second, hidden", "\(Self.two) = synthetic-value, ask"])
    }

    /// Any other change waits for the send of the version that it replaces.
    func testAnotherChangeWaitsForTheSend() async throws {
        let steps: [(what: String, change: (Mac) throws -> Void)] = [
            ("edit", { try $0.change(Self.one, to: "synthetic-third") }), ("unhide", { try $0.set(Self.one, .allowed) }),
            ("nothing", { _ in })
        ]
        for step in steps {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0]
            try a.create(Self.one)
            try await assertSame(macs)
            let log = try await a.logged(), name = try name(a, Self.one)
            try a.change(Self.one, to: large())
            let (hold, turn) = await sending(a)
            try step.change(a)
            await a.coordinator.noteChange()
            let hasYielded = try await hasYielded(a)
            XCTAssertFalse(hasYielded, step.what)
            await hold.release()
            _ = try await turn.value
            try await a.send()
            XCTAssertEqual(log.items, step.what == "nothing" ? [[name]] : [[name], [name]], step.what)
            try await assertSame(macs)
        }
    }

    // MARK: Another credential

    /// A restriction or a deletion does not wait for an upload of the last class, and any other change does. The upload goes
    /// again after the others of its class, and CloudKit may have had it.
    func testARestrictionMakesRoomForItself() async throws {
        for (isSaved, deletes) in [(false, false), (true, false), (false, true)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], what = "saved: \(isSaved), deletes: \(deletes)"
            try a.create(Self.one, permission: .allowed)
            try await assertSame(macs)
            let log = try await a.logged(), one = try name(a, Self.one)
            try a.create("SYNTHETIC-first", large())
            try a.create("SYNTHETIC-second", large() + large())
            let first = try name(a, "SYNTHETIC-first"), second = try name(a, "SYNTHETIC-second")
            let (hold, turn) = await sending(a, at: isSaved ? .reply : .request)
            try a.create("SYNTHETIC-small")
            await a.coordinator.noteChange()
            let hasYielded = try await hasYielded(a)
            XCTAssertFalse(hasYielded, what)
            if deletes { try a.delete(Self.one) } else { try a.set(Self.one, .hidden) }
            await a.coordinator.noteChange()
            await hold.cancelled()
            _ = try await turn.value
            let digest = try await onServer(try a.item("SYNTHETIC-first"), for: a)?.digest
            XCTAssertEqual(digest == nil, !isSaved, what)
            try await a.send()
            XCTAssertEqual(log.items, [[first], [one, try name(a, "SYNTHETIC-small")], [second], [first]], what)
            if isSaved {
                let after = try await onServer(try a.item("SYNTHETIC-first"), for: a)?.digest
                XCTAssertEqual(after, digest, "it met itself")
            }
            try await assertSame(macs)
        }
    }

    /// An upload that reaches its deadline while it is being ended took its time all the same, so it waits its hour.
    func testAnUploadThatTimesOutAsItEndsWaits() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        try a.create(Self.one, permission: .allowed)
        try await assertSame(macs)
        let log = try await a.logged(), one = try name(a, Self.one)
        try a.create(Self.two, large())
        let two = try name(a, Self.two)
        // It has not returned yet when the Hide comes.
        let (hold, turn) = await sending(a, ignoringCancel: true)
        a.awake.advance(by: SyncTransportDeadline.standard)
        await hold.cancelled()
        try a.set(Self.one, .hidden)
        await a.coordinator.noteChange()
        let hasYielded = try await hasYielded(a)
        XCTAssertTrue(hasYielded)
        await hold.release()
        _ = try await turn.value
        try await a.send()
        XCTAssertEqual(log.items, [[two], [one]])
        a.clock.advance(by: 3_600)
        try await a.sync()
        XCTAssertEqual(log.items, [[two], [one], [two]])
        try await assertSame(macs)
    }

    /// An upload of a restriction goes on when another one comes, and so does a batch of small bodies.
    func testARestrictionEndsNothingOfItsClassAndNothingShort() async throws {
        for isUpload in [true, false] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0]
            try a.create(Self.one, isUpload ? large() : "synthetic-value", permission: .allowed)
            try a.create(Self.two, isUpload ? large() + large() : "synthetic-value", permission: .allowed)
            try await assertSame(macs)
            let log = try await a.logged()
            if isUpload { try a.set(Self.one, .hidden) } else { try a.change(Self.one, to: "synthetic-second") }
            let (hold, turn) = await sending(a)
            try a.set(Self.two, .hidden)
            await a.coordinator.noteChange()
            let hasYielded = try await hasYielded(a)
            XCTAssertFalse(hasYielded)
            await hold.release()
            _ = try await turn.value
            try await a.send()
            XCTAssertEqual(log.items, try [[name(a, Self.one)], [name(a, Self.two)]])
            try await assertSame(macs)
        }
    }

    /// A statement goes before every upload, a restriction's included, and so does the head that one is to name. A batch of
    /// small bodies is over soon.
    func testAStatementMakesRoomForItself() async throws {
        for (what, isUpload) in [("rotate", true), ("rotate", false), ("head", true)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0]
            try a.create(Self.one, isUpload ? large() : "synthetic-value", permission: .allowed)
            try await assertSame(macs)
            let log = try await a.logged(), one = try name(a, Self.one)
            try a.create(Self.two)
            try await a.send()
            log.clear()
            try a.set(Self.one, .hidden)
            let (hold, turn) = await sending(a), coordinator = a.coordinator!
            if what == "head" {
                _ = try await coordinator.saveHead()
                await hold.cancelled()
                _ = try await turn.value
            } else {
                let rotation = Task { try await a.rotate() }
                if !isUpload {
                    try await until("it waits") { await !coordinator.waiting.isEmpty }
                    let hasYielded = try await hasYielded(a)
                    XCTAssertFalse(hasYielded)
                    await hold.release()
                }
                _ = try await (turn.value, rotation.value)
            }
            try await a.send()
            let saves = isUpload ? 2 : 1
            XCTAssertEqual(Array(log.items.prefix(saves)), Array(repeating: [one], count: saves), what)
            XCTAssertEqual(log.items.count, what == "rotate" ? saves + 1 : saves, "the last batch is what goes under the new epoch")
            // Between the two: the statement, or the head.
            XCTAssertFalse(log.batches[1].saves.contains { $0.name == one }, what)
            try await assertSame(macs)
        }
    }

    /// So does a statement that an earlier call stored and got no answer for, when it is finished. With none stored there is
    /// nothing to send, and the upload goes on.
    func testAStoredStatementMakesRoomForItself() async throws {
        for isStored in [true, false] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], what = "stored: \(isStored)"
            try a.create(Self.one)
            try await assertSame(macs)
            let log = try await a.logged(), coordinator = a.coordinator!
            if isStored {
                a.transport.failNext(.send, with: .other)
                await assertThrows(SyncTransportError.other) { try await a.rotate() }
            }
            log.clear()
            try a.change(Self.one, to: large())
            let (hold, turn) = await sending(a, ignoringCancel: true)
            let finishing = Task { try await coordinator.finishAppend() }
            try await until("it waits") { await !coordinator.waiting.isEmpty }
            let hasYielded = try await hasYielded(a)
            XCTAssertEqual(hasYielded, isStored, what)
            await hold.release()
            _ = try await turn.value
            let statement = try await finishing.value
            XCTAssertEqual(statement?.kind, isStored ? .rotate : nil, what)
            try await a.send()
            let one = try name(a, Self.one)
            XCTAssertEqual(log.items, isStored ? [[one], [one]] : [[one]], what)
            try await assertSame(macs)
        }
    }

    // MARK: A slow fetch

    /// A Hide does not wait for a fetch that was given longer than the standard deadline: another one takes its place at
    /// once, and the Hide goes after it. An edit waits, and so does a Hide before the first complete fetch.
    func testARestrictionDoesNotWaitForASlowFetch() async throws {
        for step in ["hide", "delete", "edit", "first"] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            try a.create(Self.one, permission: .allowed)
            try await assertSame(macs)
            let log = try await a.logged()
            if step == "first" { try await a.relaunch() }
            let coordinator = a.coordinator!
            a.transport.failNext(.fetch, with: .timedOut)
            await assertThrows(SyncTransportError.timedOut) { try await coordinator.refresh() }
            log.clear()
            let hold = a.transport.holdNext(.fetch), fetch = Task { try await coordinator.refresh() }
            await hold.reached()
            switch step {
            case "edit": try a.change(Self.one, to: "synthetic-second")
            case "delete": try a.delete(Self.one)
            default: try a.set(Self.one, .hidden)
            }
            await coordinator.noteChange()
            let isCut = step == "hide" || step == "delete"
            if isCut {
                await hold.cancelled()
            } else {
                for _ in 0..<50 { await Task.yield() }
                let isSlow = await coordinator.isFetchingSlowly
                XCTAssertTrue(isSlow, step)
                await hold.release()
            }
            try await fetch.value
            XCTAssertEqual(log.fetchCount, isCut ? 2 : 1, step)
            try await a.send()
            try await b.coordinator.refresh()
            XCTAssertTrue(try a.isIdle, step)
            try await assertSame(macs)
        }
    }

    /// The fetch that takes the place of a slow one has the standard deadline, and the next scheduled one the longer again.
    func testAFetchThatWasEndedKeepsItsDeadline() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        try a.create(Self.one, permission: .allowed)
        try await assertSame(macs)
        let coordinator = a.coordinator!
        a.transport.failNext(.fetch, with: .timedOut)
        await assertThrows(SyncTransportError.timedOut) { try await coordinator.refresh() }
        let hold = a.transport.holdNext(.fetch), fetch = Task { try await coordinator.refresh() }
        await hold.reached()
        try a.set(Self.one, .hidden)
        let other = a.transport.holdNext(.fetch)
        await coordinator.noteChange()
        await other.reached()
        let isSlow = await coordinator.isFetchingSlowly
        XCTAssertFalse(isSlow)
        a.awake.advance(by: SyncTransportDeadline.standard)
        await assertThrows(SyncTransportError.timedOut) { try await fetch.value }
        let limit = await coordinator.fetchLimit
        XCTAssertEqual(limit, .seconds(1_200))
        try await assertSame(macs)
    }

    /// An append reads for itself, so nothing follows a slow fetch that it ends, unless a Hide has ended it too.
    func testAnAppendReadsForItself() async throws {
        for hides in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0]
            try a.create(Self.one, permission: .allowed)
            try await assertSame(macs)
            let coordinator = a.coordinator!
            a.transport.failNext(.fetch, with: .timedOut)
            await assertThrows(SyncTransportError.timedOut) { try await coordinator.refresh() }
            let hold = a.transport.holdNext(.fetch), fetch = Task { try await coordinator.refresh() }
            await hold.reached()
            if hides { try a.set(Self.one, .hidden) }
            await coordinator.noteChangeAndAppend()
            if hides { try await fetch.value } else { await assertThrows(SyncTransportError.cancelled) { try await fetch.value } }
            try await assertSame(macs)
        }
    }

    // MARK: Retries

    /// Two Hides whose content is in an asset: each takes an upload of its own. The first times out, which holds the second
    /// one up for no longer than that, and it goes again an hour later, not with the scheduled fetches before, or when the
    /// App starts anew.
    func testTwoHidesInAssets() async throws {
        for relaunches in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            try a.create(Self.one, large(), permission: .allowed)
            try a.create(Self.two, large("y") + large("y"), permission: .allowed)
            try await assertSame(macs)
            var log = try await a.logged()
            let one = try name(a, Self.one), two = try name(a, Self.two)
            for name in [Self.one, Self.two] { try a.set(name, .hidden) }
            a.transport.failNext(.send, with: .timedOut)
            try await a.send()
            XCTAssertEqual(log.items, [[one], [two]])
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.shown.map { String($0.suffix(7)) }, ["allowed", " hidden"])
            var status = try await a.status
            XCTAssertEqual(status.notSynced.map(\.value), [.timedOut])
            for _ in 0..<11 {
                a.clock.advance(by: 300)
                try await a.sync()
            }
            XCTAssertEqual(log.items.count, 2)
            if relaunches { log = try await a.logged(isFresh: true) } else { a.clock.advance(by: 300) }
            try await a.sync()
            XCTAssertEqual(log.items.last, [one])
            status = try await a.status
            XCTAssertEqual(status.notSynced, [:])
            try await assertSame(macs)
        }
    }

    // MARK: A frozen Mac

    /// A frozen Mac sends no content. What a version of its own restricts that CloudKit has not confirmed goes out alone, and
    /// so does what the person hides over one, with the content that CloudKit did confirm. A credential that has none waits.
    func testAFrozenMacWithUnconfirmedVersions() async throws {
        for isSaved in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], names = ["both", "edit", "unhide"]
            for name in names { try a.create("SYNTHETIC-\(name)", permission: name == "unhide" ? .hidden : .allowed) }
            try await assertSame(macs)
            let log = try await a.logged(), records = try names.map { try name(a, "SYNTHETIC-\($0)") }
            try a.change("SYNTHETIC-both", to: "synthetic-second")
            try a.set("SYNTHETIC-both", .hidden)
            try a.change("SYNTHETIC-edit", to: "synthetic-second")
            try a.set("SYNTHETIC-unhide", .allowed)
            try a.create("SYNTHETIC-new", permission: .allowed)
            // The restriction goes in a batch of its class, and all of it in one here.
            a.transport.failNext(.send, with: .other, after: isSaved ? 200 : 0)
            try await a.send()
            XCTAssertEqual(try a.vault.syncBuiltVersions().count, 4)

            server.withhold(from: "A") { name in records.contains { $0.text == name } }
            insert(try await b.head(1_000, at: 9, digest: Mac.digest("other")))
            a.clock.advance(by: 60)
            for name in ["edit", "unhide", "new"] { try a.set("SYNTHETIC-\(name)", .hidden) }
            log.clear()
            try await a.sync()
            let isFrozen = await a.coordinator.isFrozen
            XCTAssertTrue(isFrozen)
            // The fetch has confirmed the new one if CloudKit has it, so it can be restricted then.
            let new = try name(a, "SYNTHETIC-new")
            XCTAssertEqual(Set(log.items.flatMap { $0 }), Set(isSaved ? records + [new] : records), "saved: \(isSaved)")
            XCTAssertEqual(log.headCount, 0)
            for name in names {
                let version = try await onServer(try a.item("SYNTHETIC-\(name)"), for: a)
                guard case .credential(let object)? = try version.map(SyncItemContent.init) else { return XCTFail(name) }
                XCTAssertEqual(object.permission, .hidden, name)
                XCTAssertEqual(object.components.map(\.value), [.text("synthetic-value")], name)
            }
            let isThere = try await onServer(try a.item("SYNTHETIC-new"), for: a) != nil
            XCTAssertEqual(isThere, isSaved)

            server.release(to: "A")
            insert(try await b.head(1_001))
            try await assertSame(macs, ["SYNTHETIC-both = synthetic-second, hidden", "SYNTHETIC-edit = synthetic-second, hidden",
                                        "SYNTHETIC-new = synthetic-value, hidden", "SYNTHETIC-unhide = synthetic-value, hidden"], "saved: \(isSaved)")
        }
    }
}

private extension SyncCoordinator {
    /// What a change and an append do before either waits for its turn, with nothing in between.
    func noteChangeAndAppend() {
        noteChange()
        makeRoom(for: .statement, readsItself: true)
    }
}
