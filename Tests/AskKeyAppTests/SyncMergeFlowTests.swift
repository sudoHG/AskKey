import AskKeyDevicesTestSupport
import AskKeyTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The merge on a joining Mac, from the scan that found its Add to a member that syncs (credential-sync spec → Joining and
/// the merge plan). Here is the whole way. What keeps a plan away is in `+Ready`, what changes under one in `+Changes`, the
/// session, stops and cancels in `+Stops`, and a fork after the Add in `+Forks`.
final class SyncMergeFlowTests: SyncMergeFlowTestCase {
    /// Two Macs with credentials of their own, from the link on A to the changes that each makes afterwards. One credential
    /// is on both, and stays one.
    func testTheWholeWay() async throws {
        try await start(isFounded: false)
        for name in ["SYNTHETIC-A", "SYNTHETIC-OLD-A", "SYNTHETIC-OWN"] { try a.mac.keep(name) }
        try b.mac.keep("SYNTHETIC-OLD-B")
        try keepLibrary()
        try await enroll()
        try await until("A has added B, and sent everything") {
            guard case .added = a.enrollment.state else { return false }
            return await a.isIdle
        }
        try await pass(5 * 60)
        try assertItIsPlanned(by: Self.nameOfA)
        let plan = try XCTUnwrap(join.plan)
        XCTAssertEqual([plan.addedHere, plan.joining, plan.same], [2, 2, 1])
        XCTAssertEqual(plan.renamed, [])

        try await merge()
        XCTAssertEqual(a.script.authenticationReasons, ["add a Mac to sync"])
        XCTAssertEqual(b.script.authenticationReasons, ["join a synced library", "merge this Mac's credentials"])
        XCTAssertEqual(b.log.count(.made), 1, "one coordinator")
        var shown = Dictionary(uniqueKeysWithValues: ["A", "OLD-A", "OLD-B", "OWN"].map { ($0, "synthetic-value, ask") })
        shown["RECYCLED"] = "synthetic-value, ask (deleted)"
        func assertBothShow(_ message: String, line: UInt = #line) async throws {
            try await self.assertBothShow(shown.map { "SYNTHETIC-\($0) = \($1)" }, message, line: line)
        }
        try await assertBothShow("the merge")
        assertItHasJoined("until the person has seen it")
        join.dismiss()
        XCTAssertNil(join.state)

        for (here, other, permission) in [(a!, "B", CredentialPermission.allowed), (b!, "A", .hidden)] {
            let mac = here.mac
            try mac.change("SYNTHETIC-OWN", to: "synthetic-edit-\(mac.name)")
            try mac.create("SYNTHETIC-NEW-\(mac.name)")
            try mac.recycle("SYNTHETIC-OLD-\(other)")
            try mac.set("SYNTHETIC-A", permission)
            shown["OWN"] = "synthetic-edit-\(mac.name), ask"
            shown["NEW-\(mac.name)"] = "synthetic-value, ask"
            shown["OLD-\(other)"] = "synthetic-value, ask (deleted)"
            shown["A"] = "synthetic-value, \(permission)"
            try await assertBothShow("the changes on \(mac.name)")
        }
        XCTAssertNil(join.state)
        XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: XCTUnwrap(SyncID(rawValue: b.mac.vault.syncBinding()!.libraryID))), .on)
    }

    /// A founds its library for B, and B looks while A still uploads. A's head comes last, and only then there is a plan,
    /// with everything in it.
    func testAFounderThatStillUploads() async throws {
        try await start(isFounded: false)
        for name in ["SYNTHETIC-1", "SYNTHETIC-2", "SYNTHETIC-3"] { try a.mac.keep(name) }
        let gate = SyncGate()
        a.log.onSend { batch in
            if batch.saves.contains(where: { $0.name.recordType == .item }) { await gate.pass() }
            return nil
        }
        try await enroll()
        try await until("A has added B") { if case .added = a.enrollment.state { true } else { false } }
        await gate.arrived()
        try await pass(5 * 60)
        try assertItIs(.reading, by: Self.nameOfA)
        let count = scans
        try await pass(Self.hour)
        try assertItIs(.missingChanges(from: Self.nameOfA), by: Self.nameOfA)
        XCTAssertEqual(scans, count)
        await gate.open()
        try await until("A has sent everything") { await a.isIdle }
        try await pass(5 * 60)
        try assertItIsPlanned(by: Self.nameOfA)
        XCTAssertEqual(join.plan?.addedHere, 3)
        try await merge()
        try await assertBothShow(Self.shows("SYNTHETIC-1", "SYNTHETIC-2", "SYNTHETIC-3"))
    }

    /// Each of A's credentials takes longer to upload than the time after which A may send its next head. B has no plan until
    /// the last one is there, and then one with all of them.
    func testAnUploadOfManyBatches() async throws {
        try await start(isFounded: false)
        let names = ["SYNTHETIC-1", "SYNTHETIC-2", "SYNTHETIC-3"], gates = names.map { _ in SyncGate() }
        // So large that each goes alone.
        for name in names { try a.mac.keep(name, String(repeating: "x", count: 1_000_000)) }
        let begun = OSAllocatedUnfairLock(initialState: 0)
        a.log.onSend { batch in
            guard batch.saves.contains(where: { $0.name.recordType == .item }) else { return nil }
            let index = begun.withLock { count in
                defer { count += 1 }
                return count
            }
            if gates.indices.contains(index) { await gates[index].pass() }
            return nil
        }
        try await enroll()
        try await until("A has added B") { if case .added = a.enrollment.state { true } else { false } }
        for (index, gate) in gates.enumerated() {
            await gate.arrived()
            try await pass(index == 0 ? 5 * 60 : Self.hour)
            try assertItIs(index == 0 ? .reading : .missingChanges(from: Self.nameOfA), nil, "batch \(index)", by: Self.nameOfA)
            await gate.open()
        }
        try await until("A has sent everything") { await a.isIdle }
        let count = scans
        try await pass(5 * 60)
        try assertItIsPlanned(by: Self.nameOfA)
        XCTAssertEqual(join.plan?.addedHere, names.count)
        try await pass(Self.hour)
        try assertItIsPlanned(by: Self.nameOfA)
        XCTAssertEqual(scans, count + 1, "one plan")
    }

    /// Whether Allow counts here that another Mac gave is the person's answer to this Merge.
    func testUseAllowFromOtherMacs() async throws {
        for (isOn, value, permission) in [(true, SyncAllowRemoteValue.on, CredentialPermission.allowed), (false, .off, .ask)] {
            try await beginWaiting()
            a.devices.syncPairing?.finish()
            try a.mac.create("SYNTHETIC-A", permission: .allowed)
            try await add()
            try await pass(5 * 60)
            try assertItIsPlanned()
            try await join.merge(allowRemote: isOn)
            assertItHasJoined()
            XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: Mac.libraryID), value)
            for _ in 0..<2 {
                let shown = try b.mac.credentials
                XCTAssertTrue(shown.contains("SYNTHETIC-A = synthetic-value, \(permission)"), "on: \(isOn), \(shown)")
                try await syncBoth()
            }
            XCTAssertTrue(try a.mac.credentials.contains("SYNTHETIC-A = synthetic-value, allowed"), "A keeps what it has")
        }
    }

    /// The library that B joins has a past: a Mac that has left, one that was removed and whose change is held, two more
    /// epochs, a recovery key, and a conflict that nobody has decided. B has all of it, and can decide it.
    func testALibraryWithAPast() async throws {
        let macs = try await beginByHand(["SYNTHETIC-A", "SYNTHETIC-EDIT"], others: ["C", "D", "E"]), a = a.mac
        let (c, d, e) = (macs[0], macs[1], macs[2]), item = try a.item("SYNTHETIC-EDIT")
        let key = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: Mac.libraryID)
        try await a.coordinator.append(approvedBy: try await a.grant(.setRecoveryKey(key.publicKeys))) {
            SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: $0.keyring.epochKeys, recoveryKey: key)
        }
        try d.create("SYNTHETIC-OF-D")
        try e.create("SYNTHETIC-OF-E")
        try await sync(d, e, a, c)
        try await e.leave(naming: try await e.coordinator.saveHead())
        try await sync(a, c)
        try await a.remove(d.admission)
        try await sync(a, c)
        try a.change("SYNTHETIC-EDIT", to: "synthetic-a")
        try c.change("SYNTHETIC-EDIT", to: "synthetic-c")
        try await assertConflict(on: item, [a, c])
        let epoch = try await a.pass.chain.state.newestEpoch, held = try a.vault.syncHolds().map(\.itemID)
        XCTAssertEqual(epoch, 3)
        XCTAssertEqual(held.count, 1)

        try await addByHand()
        try await sync(a)
        try await pass(5 * 60)
        try assertItIsPlanned()
        let plan = try XCTUnwrap(join.plan)
        XCTAssertEqual([plan.addedHere, plan.openConflicts, plan.removedMacChanges, plan.joining], [3, 1, 1, 2])
        try await merge()
        try await syncBoth()
        XCTAssertEqual(try b.mac.vault.syncConflicts().map(\.itemID), [item])
        XCTAssertEqual(try b.mac.vault.syncHolds().map(\.itemID), held)
        try b.mac.decide(.keepThisMacs)
        try await syncBoth()
        try await sync(c)
        for mac in [a, c] {
            // It had that one before D was removed, and hides it until somebody decides. B only has it to decide.
            XCTAssertEqual(try mac.shown.filter { !$0.hasPrefix("SYNTHETIC-OF-D") }, try b.mac.shown, mac.name)
        }
        XCTAssertEqual(try a.undecided, try b.mac.undecided)
        XCTAssertEqual(try a.vault.syncConflicts().count, 0)
        XCTAssertTrue(try a.shown.contains("SYNTHETIC-OF-E = synthetic-value, ask"))
    }
}
