import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The chain as the coordinator follows and extends it (credential-sync spec → Membership statements,
/// Transport seam, Receiving).
final class SyncChainCoordinatorTests: SyncCoordinatorTestCase {
    func testAMacFoundsAndAnotherJoins() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let (first, second) = (try await a.pass, try await b.pass)
        XCTAssertEqual(first.chain.path.map(\.digest), second.chain.path.map(\.digest))
        XCTAssertEqual(first.chain.path.map(\.kind), [.found, .add])
        XCTAssertEqual(first.keyring.epochKeys, second.keyring.epochKeys)
        XCTAssertEqual(a.identity.approvals, 2, "Found and Add")
        // Both read on after a relaunch, from what they stored.
        for mac in macs { try await mac.relaunch() }
        let rotation = try await b.rotate()
        try await a.coordinator.refresh()
        let after = try await a.pass, other = try await b.pass
        XCTAssertEqual(after.chain.tip, rotation)
        XCTAssertEqual(after.missingEnvelopes, [])
        XCTAssertEqual(after.keyring.epochKeys[2], other.keyring.epochKeys[2])
    }

    // MARK: Restarts and lost answers

    /// The App stops after each step of founding in turn. The Found is signed once, and what the server
    /// takes in the end is what was stored before the first send.
    func testFoundingContinuesFromEachStep() async throws {
        let steps: [(call: InMemorySyncTransport.Call, progress: Int, isStored: Bool)] =
            [(.createZone, 1, false), (.fetchRecords, 0, true), (.send, 0, true), (.send, 1, true)]
        for step in steps {
            let a = try mac("A\(step)", on: InMemorySyncServer())
            try a.begin()
            a.transport.failNext(step.call, with: .timedOut, after: step.progress)
            let grant = try await a.grant(.found(a.member))
            await assertThrows(SyncTransportError.timedOut) { try await a.coordinator.found(a.member, approvedBy: grant) }
            let stored = try a.stored
            XCTAssertEqual(stored != nil, step.isStored)
            try await a.relaunch()
            let consent = try await a.grant(.found(a.member)), sent = a.server.records(in: SyncTestMac.libraryID)
            let found = try await a.coordinator.found(a.member, approvedBy: consent)
            XCTAssertEqual(found.bytes, stored ?? found.bytes)
            if !sent.isEmpty { XCTAssertEqual(a.server.records(in: SyncTestMac.libraryID), sent, "the tip names it already") }
            XCTAssertEqual(a.identity.approvals, 1, "\(step)")
            XCTAssertNil(try a.stored)
            XCTAssertNil(try a.vault.syncTransportState(), "no engine before this Mac is a member")
            // Founded already: nothing more is signed or sent.
            try await a.relaunch()
            let again = try await a.coordinator.found(a.member, approvedBy: consent)
            XCTAssertEqual(again, found)
        }
    }

    /// What is staged when the App stops is followed after the relaunch, and a fetch that failed leaves
    /// this Mac incomplete until one succeeds.
    func testAnIncompleteFetchKeepsItsPages() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let rotation = try await a.rotate()
        try await a.rotate()
        b.transport.pageSize = 1
        b.transport.failNext(.fetch, with: .other, after: 2)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        let isComplete = await b.coordinator.isComplete
        XCTAssertFalse(isComplete)
        let reached = try await b.pass.chain.tip
        XCTAssertEqual(reached, rotation, "it follows what it staged")
        try await b.relaunch()
        try await b.coordinator.refresh()
        let tips = (try await a.pass.chain.tip, try await b.pass.chain.tip)
        XCTAssertEqual(tips.0, tips.1)
        let isCompleteNow = await b.coordinator.isComplete
        XCTAssertTrue(isCompleteNow)
    }

    // MARK: A tip that moves

    func testAMovedTipIsFollowedByAReplacement() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1]), c = try mac("C")
        let hold = a.transport.holdNext(.send, at: .request)
        async let added = a.add(c)
        await hold.reached()
        let dropped = try XCTUnwrap(try a.stored)
        let rotation = try await b.rotate()
        await hold.release()
        _ = try await added
        let pass = try await a.pass
        XCTAssertEqual(pass.chain.path.map(\.kind), [.found, .add, .rotate, .add])
        XCTAssertEqual(pass.chain.tip.predecessor, rotation.digest)
        XCTAssertNotEqual(pass.chain.tip.bytes, dropped)
        XCTAssertEqual(a.identity.approvals, 4, "Found, Add, and the second Add with its replacement")
        XCTAssertFalse(server.records(in: SyncTestMac.libraryID).contains { $0.name == (try? SyncStatement(bytes: dropped))?.recordName.text })
        try await c.join(addedBy: a)
        let keys = try await c.pass.keyring.epochKeys
        XCTAssertEqual(Set(keys.keys), [1, 2], "the replacement holds the epoch the tip moved to")
    }

    func testAChangeThatNoLongerAppliesSignsNoReplacement() async throws {
        let macs = try await library("A", "B", "C")
        let (a, b, c) = (macs[0], macs[1], macs[2])
        let target = try c.admission
        let hold = a.transport.holdNext(.send, at: .request)
        let removal = Task { try await a.remove(target) }
        await hold.reached()
        try await b.remove(target)
        await hold.release()
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await removal.value }
        XCTAssertNil(try a.stored)
        let path = try await a.pass.chain.path
        XCTAssertEqual(path.map(\.kind), [.found, .add, .add, .remove])
    }

    /// A Recovery, and each later statement that rotates, carries an envelope for the recovery key.
    func testARecoveryKeyGetsItsEnvelopes() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let key = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: SyncTestMac.libraryID)
        let grant = try await a.grant(.setRecoveryKey(key.publicKeys))
        let recovery = try await a.coordinator.append(approvedBy: grant) { pass in
            SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
        }
        let rotation = try await b.rotate()
        for (statement, signer, epochs) in [(recovery, a, [1]), (rotation, b, [1, 2])] {
            let digest = try XCTUnwrap(statement.recoveryEnvelope)
            let envelope = try SyncEnvelope(bytes: XCTUnwrap(try record(.recoveryEnvelope(digest)).body))
            let keys = try envelope.open(recoveryKey: key).accept(statement, signerCard: signer.card)
            XCTAssertEqual(keys.epochKeys.keys.sorted().map(Int.init), epochs)
        }
    }

    // MARK: Ends of the binding

    func testItsOwnRemovalEndsTheBinding() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        try await a.remove(b.admission)
        try await b.coordinator.refresh()
        let ended = try await b.pass.update.ended
        XCTAssertEqual(ended, .removed)
        XCTAssertEqual(try b.vault.syncBinding()?.state, .removed)
        await assertThrows(SyncTransportError.stalePermit) { try await b.coordinator.refresh() }
        XCTAssertNil(try SyncCoordinator(vault: b.vault, backend: b.backend, identity: b.identity))
    }

    /// The Leave of a Mac that cancels its join, before it is a member: no engine, and a grant that
    /// outlives the management session.
    func testAJoiningMacCancels() async throws {
        let a = try mac("A"), b = try mac("B")
        try await a.found()
        try b.beginJoin(with: a)
        try await b.relaunch()
        let early = try await b.coordinator.join(transcript: SyncTestMac.transcript("B"), addedBy: a.card)
        XCTAssertEqual(early, .noAdd)
        // An Add whose record gives its envelope another length is none.
        let add = try await a.add(b), good = try record(add.recordName)
        var bad = good
        bad.envelopes?.replaceSubrange(1..<5, with: Data(count: 4))
        insert(bad)
        let malformed = try await b.coordinator.join(transcript: SyncTestMac.transcript("B"), addedBy: a.card)
        XCTAssertEqual(malformed, .noAdd)
        insert(good)
        try b.cancelJoin(for: 60)
        let grant = try b.cancellationGrant()
        b.vault.endManagementSession()
        // The Add of another Mac than the one this Mac enrolled with is not taken.
        let stranger = try await b.coordinator.join(transcript: SyncTestMac.transcript("B"), addedBy: b.card)
        XCTAssertEqual(stranger, .noAdd)
        // Nor another card of that Mac, although its keys sign for both.
        let other = try DeviceCard.make(identity: a.identity, platform: .macOS, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let mistaken = try await b.coordinator.join(transcript: SyncTestMac.transcript("B"), addedBy: other)
        XCTAssertEqual(mistaken, .noAdd)
        let joined = try await b.coordinator.join(transcript: SyncTestMac.transcript("B"), addedBy: a.card)
        XCTAssertEqual(joined, .joined)
        let leave = try await b.coordinator.append(approvedBy: grant) { _ in
            SyncChainDraft(body: .leave(.joinCancelled, finalHead: nil))
        }
        XCTAssertEqual(try b.vault.syncBinding()?.state, .left)
        // Nothing of the library stays with the binding that says how it ended.
        XCTAssertEqual(try b.rows().filter { $0.hasPrefix("sync_") && !$0.hasPrefix("sync_state") }, [])
        XCTAssertEqual(try b.rows().count { $0.hasPrefix("sync_state") }, 1)
        try await a.coordinator.refresh()
        let path = try await a.pass.chain.path.suffix(2)
        XCTAssertEqual(path.first?.digest, leave.digest)
        XCTAssertEqual(path.last?.body, .rotate(leaves: [leave.digest], newEpoch: 2, departed: [], recoveryKey: .keep))
    }

    /// Before it has found its Add, B judges only what leads there. Any other statement that it cannot read is none of its
    /// business, and one that is missing below the Add is no answer at all.
    func testWhatAJoiningMacMakesOfAChainThatItCannotRead() async throws {
        for budget in [SyncStagedRow.budget, 1] {
            try await startOver()
            let a = try mac("A"), b = try mac("B")
            b.budget = budget
            try await a.found()
            let key = try await a.pass.keyring.membershipKey
            let below = try await a.rotate().recordName, good = try record(below)
            insert(try newer(good, sealed: false, membershipKey: key))
            try b.beginJoin(with: a)
            try await b.relaunch()
            let join = { try await b.coordinator.join(transcript: SyncTestMac.transcript("B"), addedBy: a.card) }
            var answer = try await join()
            XCTAssertEqual(answer, .noAdd)
            insert(good)
            let add = try await a.add(b).recordName
            for name in [below, add] {
                let good = try record(name)
                for sealed in [false, true] {
                    insert(try newer(good, sealed: sealed, membershipKey: key))
                    answer = try await join()
                    XCTAssertEqual(answer, .needsNewerVersion, "budget \(budget), the Add: \(name == add), sealed: \(sealed)")
                }
                insert(good)
            }
            server.deleteRecord(named: good.name, in: SyncTestMac.libraryID)
            await assertThrows(SyncChainViolation.unknownStatement, join)
            XCTAssertNil(try b.vault.syncBinding()?.admission)
            insert(good)
            answer = try await join()
            XCTAssertEqual(answer, .joined)
        }
    }

    /// Whatever ends a call's authority, what it reads afterwards changes nothing, although the server
    /// answered. Under the same library joined again, too.
    func testWorkOfAnEndedPermitIsDropped() async throws {
        let ends: [(String, @MainActor (SyncTestMac) async throws -> Void)] = [
            ("the gate closed", { $0.reopenGate() }),
            ("another account", { $0.openGate(account: "synthetic-other") }),
            ("the same library joined again", { mac in
                try mac.vault.store.writeSyncTables { try $0.endBinding(.left) }
                _ = try mac.vault.beginSyncBinding(libraryID: SyncTestMac.libraryID, userRecordName: SyncTestMac.account)
            }),
            ("stopped", { mac in Task { await mac.coordinator.stop() } })
        ]
        for (name, end) in ends {
            for call in [InMemorySyncTransport.Call.fetch, .send] {
                let a = try mac("A \(name) \(call)", on: InMemorySyncServer())
                try await a.found()
                try await a.coordinator.refresh()
                let before = try await a.pass.chain.tip, hold = a.transport.holdNext(call, ignoringCancel: true)
                async let appended = a.rotate()
                await hold.reached()
                let stored = try a.stored
                try await end(a)
                // Closing the gate and stopping cancel what the transport runs. A binding that ends does not.
                if name != "the same library joined again" { await hold.cancelled() }
                await hold.release()
                do {
                    _ = try await appended
                    XCTFail("\(name), \(call)")
                } catch { XCTAssertTrue([.stalePermit, .cancelled].contains(error as? SyncTransportError), "\(name), \(call): \(error)") }
                let pass = try await a.pass
                XCTAssertEqual(pass.chain.tip, before, "\(name), \(call)")
                let isComplete = await a.coordinator.isComplete
                XCTAssertFalse(isComplete, "\(name), \(call)")
                XCTAssertEqual(try a.vault.store.readSyncTables { try $0.rows(.inbound).count }, 0, "\(name), \(call)")
                if name != "the same library joined again" { XCTAssertEqual(try a.stored, stored, "\(name), \(call)") }
                guard name == "the gate closed", call == .send else { continue }
                // It had reached the server, and the stored append says so.
                let settled = try await a.coordinator.finishAppend()
                XCTAssertEqual(settled?.bytes, stored)
            }
        }
    }

    /// The sink refuses by itself once the coordinator stops: also a transport that calls it under the gate lock, as it must,
    /// but without asking the permit, writes nothing more. The binding and the gate still stand.
    func testAStoppedSinkTakesNothing() async throws {
        let a = try mac("A"), kept = KeptSink(), access = a.vault.deviceAccess
        try await a.found()
        try await a.relaunch { SyncObservedReads(base: $0, handing: { kept.keep($0) }) }
        try await a.coordinator.refresh()
        let sink = try XCTUnwrap(kept.sink), page = SyncInboundPage(records: [try record(.tip)])
        func staged() throws -> Int { try a.vault.store.readSyncTables { try $0.rows(.inbound).count } }
        try access.serialized {
            try sink.stage(page)
            try sink.saveTransportState(Data("synthetic running".utf8))
        }
        XCTAssertEqual(try staged(), 1)
        await a.coordinator.stop()
        for write in [{ try sink.stage(page) }, { try sink.saveTransportState(Data("synthetic stopped".utf8)) }] {
            XCTAssertThrowsError(try access.serialized(write)) { XCTAssertEqual($0 as? SyncTransportError, .stalePermit) }
        }
        XCTAssertEqual(try staged(), 1)
        XCTAssertEqual(try a.vault.syncTransportState(), Data("synthetic running".utf8))
    }

    /// What an earlier scan staged may be gone from the server.
    func testAScanStartsOverAClearedStage() async throws {
        let a = try mac("A"), b = try mac("B")
        try await a.found()
        let head = try await a.head()
        insert(head)
        try b.begin()
        b.transport.failNext(.scanZone, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        server.deleteRecord(named: head.name, in: SyncTestMac.libraryID)
        try await b.coordinator.refresh()
        let staged = try b.vault.store.readSyncTables { try $0.rows(.inbound).count }
        XCTAssertEqual(staged, server.records(in: SyncTestMac.libraryID).count)
    }

    /// A member may hold what this record is, so nothing is judged without it. Only a restore goes on.
    func testAScanWithoutOneRecordIsIncomplete() async throws {
        let a = try mac("A"), b = try mac("B")
        try await a.found()
        insert(try await a.item(SyncTestMac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        try b.begin()
        b.transport.unreadableRecords = [SyncRecordName.item(SyncTestMac.id("item")).text: .other]
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        var isComplete = await b.coordinator.isComplete
        XCTAssertFalse(isComplete)
        b.transport.unreadableRecords = [:]
        try await b.coordinator.refresh()
        isComplete = await b.coordinator.isComplete
        XCTAssertTrue(isComplete)
    }

    /// The transport does not notice a binding that ends once the last page is staged.
    func testACompletedScanIsCheckedAgain() async throws {
        let a = try mac("A"), b = try mac("B"), store = try b.vault.store
        try await a.found()
        try b.begin { transport in
            SyncObservedReads(base: transport, then: { try? store.writeSyncTables { try $0.endBinding(.reset) } })
        }
        await assertThrows(SyncTransportError.stalePermit) { try await b.coordinator.refresh() }
        let isComplete = await b.coordinator.isComplete
        XCTAssertFalse(isComplete)
    }

    /// The gate closes once the pages are staged and before the chain is followed: they stay staged.
    func testAChainChangeOfAnEndedPermitIsDropped() async throws {
        let a = try mac("A"), access = a.vault.deviceAccess, closing = Closing()
        try a.begin { transport in SyncObservedReads(base: transport, then: { if closing.isDue() { access.invalidateAccount() } }) }
        let grant = try await a.grant(.found(a.member))
        try await a.coordinator.found(a.member, approvedBy: grant)
        closing.next()
        await assertThrows(SyncTransportError.stalePermit) { try await a.coordinator.refresh() }
        XCTAssertFalse(try a.vault.store.readSyncTables { try $0.rows(.inbound).isEmpty })
        a.openGate()
        try await a.coordinator.refresh()
        XCTAssertTrue(try a.vault.store.readSyncTables { try $0.rows(.inbound).isEmpty })
    }

    /// A local change holds the agent's exclusive change while it waits for the gate, so nothing here may
    /// wait for that change.
    func testFollowingTheChainTakesNoExclusiveChange() async throws {
        let macs = try await library("A", "B")
        let wasPaused = try macs[1].vault.agentAccessGate.beginExclusiveChange()
        try await macs[0].rotate()
        try await macs[1].coordinator.refresh()
        try await macs[1].rotate()
        macs[1].vault.agentAccessGate.endExclusiveChange(paused: wasPaused)
        let path = try await macs[1].pass.chain.path
        XCTAssertEqual(path.count, 4)
    }

    /// An operation that waits keeps the permit it asked with, so it does not run once the gate closed and
    /// opened again.
    func testAnOperationThatWaitedOverAClosedGateDoesNotRun() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        let hold = a.transport.holdNext(.fetch, ignoringCancel: true)
        let running = Task { try await a.coordinator.refresh() }
        await hold.reached()
        let waiting = Task { try await a.rotate() }
        while await a.coordinator.waiting.isEmpty { await Task.yield() }
        a.reopenGate()
        await hold.release()
        _ = await running.result
        await assertThrows(SyncTransportError.stalePermit) { try await waiting.value }
        XCTAssertNil(try a.stored)
        XCTAssertEqual(server.records(in: SyncTestMac.libraryID).filter { $0.name.hasPrefix("s_") }.count, 2)
    }

    func testOperationsRunOneAtATime() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let hold = a.transport.holdNext(.fetch)
        async let first: Void = a.coordinator.refresh()
        await hold.reached()
        async let second: Void = a.coordinator.refresh()
        async let rotation = a.rotate()
        try await until("both wait") { await a.coordinator.waiting.count == 2 }
        let isComplete = await a.coordinator.isComplete
        XCTAssertFalse(isComplete, "a fetch is running")
        await hold.release()
        try await first
        try await second
        let tip = try await rotation
        try await b.coordinator.refresh()
        let seen = try await b.pass.chain.tip
        XCTAssertEqual(seen, tip)
    }
}

/// The sink that a transport was handed, which it keeps only weakly itself.
private final class KeptSink: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (any SyncInboundSink)?
    var sink: (any SyncInboundSink)? { lock.withLock { last } }
    func keep(_ sink: any SyncInboundSink) { lock.withLock { last = sink } }
}

/// Says once that the gate is to close.
private final class Closing: @unchecked Sendable {
    private let lock = NSLock()
    private var due = false
    func next() { lock.withLock { due = true } }
    func isDue() -> Bool { lock.withLock { defer { due = false }; return due } }
}
