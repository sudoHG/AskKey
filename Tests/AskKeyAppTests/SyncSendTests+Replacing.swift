import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a save replaces: never another Mac's version that this one does not cover, and never a record that this Mac has
/// not taken in (credential-sync spec → Transport seam; Sending → Before every send).
extension SyncSendTests {
    /// A credential that both Macs have, and a log of what A sends. A does not hear of what then happens to its record.
    private func shared(_ names: String...) async throws -> (macs: [Mac], log: SyncSendLog, id: SyncID, name: SyncRecordName) {
        let macs = try await library(names[0], names[1], names.count > 2 ? names[2] : "C"), id = try macs[0].create("SYNTHETIC-ONE")
        try await assertSame(macs)
        let log = try await macs[0].logged(), name = SyncRecordName.item(id)
        server.withhold(from: "A") { $0 == name.text }
        return (macs, log, id, name)
    }

    /// Two Macs edit the same credential at the same time. The save of the second one meets the first one's version, and
    /// nothing of it is lost: both Macs show the conflict, and the decision ends it on both. A body in an asset makes no
    /// difference, on either side.
    func testAVersionThatMeetsAnotherMacsBecomesAConflict() async throws {
        for (index, isLarge) in [(false, false), (true, false), (false, true), (true, true)].enumerated() {
            try await startOver()
            let (macs, log, id, name) = try await shared("A", "B"), a = macs[0], b = macs[1]
            let ours = isLarge.0 ? large("a") : "synthetic-a", theirs = isLarge.1 ? large("b") : "synthetic-b"
            try b.change("SYNTHETIC-ONE", to: theirs)
            try await b.sync()
            let written = try await onServer(id, for: b)
            try a.change("SYNTHETIC-ONE", to: ours)
            // The fetch before the send does not bring it, and CloudKit refuses the save.
            try await a.coordinator.refresh(beforeSend: true)
            if isLarge.1 { server.release(to: "A") }
            try await a.send()
            let kept = try await onServer(id, for: b)
            XCTAssertEqual(kept, written, "case \(index)")
            XCTAssertEqual(try a.vault.syncConflicts().map(\.itemID), [id])
            XCTAssertEqual(log.items.first, [name])
            XCTAssertEqual(log.items.flatMap { $0 }.count, 2, "the refused save, and the branch")
            server.release(to: "A")
            try await assertConflict(on: id, macs, "case \(index)")

            let choices: [SyncResolutionChoice] = [.keepBoth, .keepThisMacs, .keepTheOthers, .keepBoth]
            try a.decide(choices[index])
            let both = ["SYNTHETIC-ONE (copy 1) = \(theirs), ask", "SYNTHETIC-ONE = \(ours), ask"]
            let expected = [both, ["SYNTHETIC-ONE = \(ours), ask"], ["SYNTHETIC-ONE = \(theirs), ask"], both][index]
            for mac in [a, b] { try await mac.sync() }
            XCTAssertEqual(try a.shown, expected, "case \(index)")
            // B's change of its own meanwhile is no reason to lose anything either.
            try await assertSame(macs, expected, "case \(index)")
        }
    }

    /// The record on the server is another one than A knew, but its version is one that A's covers: read, taken in, and
    /// replaced.
    func testAnOlderVersionInANewRecordIsReplaced() async throws {
        let (macs, log, _, name) = try await shared("A", "B"), a = macs[0]
        insert(try record(name))
        try a.change("SYNTHETIC-ONE", to: "synthetic-second")
        try await a.send()
        XCTAssertEqual(log.items, [[name], [name]])
        XCTAssertEqual(log.reads, [])
        server.release(to: "A")
        try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-second, ask"])
    }

    /// A server that answers every save with a new record keeps the cycle busy three times for each scheduled fetch. The
    /// other items go.
    func testAServerThatNeverTakesASaveDoesNotKeepTheCycleBusy() async throws {
        let (macs, log, _, name) = try await shared("A", "B"), a = macs[0], old = try record(name), server = server
        log.onSend { if $0.saves.contains(where: { $0.name == name }) { server.insert(old, in: Mac.libraryID) } }
        try a.change("SYNTHETIC-ONE", to: "synthetic-second")
        try a.create("SYNTHETIC-TWO")
        try await a.send()
        XCTAssertEqual(log.items.count { $0.contains(name) }, 3)
        XCTAssertEqual(try a.vault.syncOutboundStatus(writer: a.identity.deviceID).waiting, [try a.item("SYNTHETIC-ONE")])
        log.clear()
        try await a.coordinator.refresh(beforeSend: true)
        try await a.send()
        XCTAssertEqual(log.items, [])
        try await a.sync()
        XCTAssertEqual(log.items.count, 3)
        log.onSend(nil)
        server.release(to: "A")
        try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-second, ask", "SYNTHETIC-TWO = synthetic-value, ask"])
    }

    /// The record that a save meets is a removed Mac's version. It is held, and A's version waits with it until the
    /// person decides.
    func testAVersionWaitsForAHeldOne() async throws {
        for choice in [SyncHoldChoice.keep, .discard] {
            try await startOver()
            let (macs, log, id, name) = try await shared("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            try c.change("SYNTHETIC-ONE", to: "synthetic-removed")
            try await c.sync()
            let written = try await onServer(id, for: b)
            try await b.remove(c.admission)
            try await a.coordinator.refresh()
            try a.change("SYNTHETIC-ONE", to: "synthetic-mine")
            log.clear()
            try await a.send()
            var there = try await onServer(id, for: b)
            XCTAssertEqual(there, written)
            let status = try await a.status
            XCTAssertEqual(status.notSynced.map(\.value), [.awaitsDecision])
            let sent = log.items.count
            for _ in 0..<2 { try await a.sync() }
            XCTAssertEqual(log.items.count, sent, "it is not offered again")
            server.release(to: "A")
            for _ in 0..<3 {
                guard let hold = try a.vault.syncHolds().first else { break }
                try a.vault.decideSyncHolds([hold], choice: choice,
                                            renameSuffix: { _, number in "(from C \(number))" }, using: .accepted)
                try await a.sync()
            }
            XCTAssertEqual(try a.vault.syncHolds(), [])
            there = try await onServer(id, for: a)
            XCTAssertNotEqual(there, written)
            XCTAssertTrue(log.items.count > sent && log.items.contains([name]))
            for _ in 0..<3 { for mac in [a, b] { try await mac.sync() } }
            XCTAssertEqual(try a.shown, try b.shown, "\(choice)")
            XCTAssertTrue(try a.isIdle, "\(choice)")
        }
    }

    /// What A cannot read under the name stays there: a record that does not open until the person ignores it, one of a
    /// newer format until an update reads it, and one whose apply fails as long as it does.
    func testARecordThatWasNotTakenInIsNotReplaced() async throws {
        for what in ["does not open", "newer format", "newer content", "fails"] {
            try await startOver()
            let (macs, log, id, name) = try await shared("A", "B"), a = macs[0], b = macs[1]
            try b.change("SYNTHETIC-ONE", to: "synthetic-b")
            try await b.sync()
            let good = try record(name)
            var strange = good
            switch what {
            case "does not open": strange.body = Data(count: 64)
            case "newer format": strange.formatVersion = 2
            case "newer content": strange = try await b.sealed(try b.version(id, [(a, 1), (b, 500)], content: Data("{}".utf8), contentFormat: 2))
            default: break
            }
            insert(strange)
            let stands = try record(name)
            try a.change("SYNTHETIC-ONE", to: "synthetic-a")
            if what == "fails" { try a.fail(id) }
            for _ in 0..<4 { try? await a.sync() }
            XCTAssertEqual(try record(name), stands, what)
            XCTAssertLessThanOrEqual(log.items.count, 4, what)
            let count = log.items.count
            for _ in 0..<2 { try await a.sync() }
            XCTAssertEqual(log.items.count, count, what)
            XCTAssertFalse(try a.isIdle, what)

            switch what {
            case "does not open":
                XCTAssertEqual(try a.setAside, [name.text])
                let status = try await a.status
                XCTAssertEqual(status.notSynced.map(\.value), [.awaitsDecision])
                XCTAssertEqual(try a.vault.ignoreSyncSetAsideRecords(using: .accepted), [name.text])
                try await a.send()
                XCTAssertEqual(try a.setAside, [], "replaced")
                XCTAssertTrue(try a.isIdle)
                // B's version was in no record any more, so B alone has both.
                try await b.sync()
                try b.decide(.keepThisMacs)
                server.release(to: "A")
                try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-b, ask"], what)
                continue
            case "fails": try a.repair(id)
            case "newer format": insert(good)
            // Only an update ends that one.
            default: continue
            }
            server.release(to: "A")
            try await assertConflict(on: id, macs, what)
            try a.decide(.keepThisMacs)
            try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-a, ask"], what)
        }
    }

    /// The record that A last saw is not known to be covered: it is read by name before anything is saved over it.
    func testARecordThatMayBeNewerIsReadFirst() async throws {
        for there in ["newer", "gone", "covered", "unreadable"] {
            try await startOver()
            let (macs, log, id, name) = try await shared("A", "B"), a = macs[0], b = macs[1], first = try record(name)
            try b.change("SYNTHETIC-ONE", to: "synthetic-b")
            try await b.sync()
            let version = try await onServer(id, for: b), theirs = try record(name)
            // What a read by name left here once.
            try a.vault.store.writeSyncTables { tables in
                var item = try XCTUnwrap(tables.itemRecord(id))
                item.payload.server = SyncServerRecord(SyncInboundItem(version: try XCTUnwrap(version), wrapEpoch: 1,
                                                                       systemFields: theirs.systemFields))
                try tables.save(item)
            }
            server.release(to: "A")
            server.withhold(from: "A") { _ in false }
            try a.change("SYNTHETIC-ONE", to: "synthetic-a")
            switch there {
            case "gone": server.deleteRecord(named: name.text, in: Mac.libraryID)
            case "covered": insert(first)
            case "unreadable": a.transport.unreadableRecords = [name.text: .timedOut]
            default: break
            }
            let before = server.records(in: Mac.libraryID).first { $0.name == name.text }
            try await a.send()
            XCTAssertEqual(log.reads, [name], there)
            switch there {
            case "newer":
                XCTAssertEqual(try record(name), before)
                try await assertConflict(on: id, macs, there)
            case "unreadable":
                XCTAssertEqual(try record(name), before)
                XCTAssertEqual(log.items, [])
                let status = try await a.status
                XCTAssertEqual(status.notSynced, [:], "no send has timed out")
                a.transport.unreadableRecords = [:]
                try await assertConflict(on: id, macs, there)
            default:
                XCTAssertEqual(log.items, [[name]], there)
                XCTAssertTrue(try a.isIdle)
                // CloudKit had lost B's version before this, so B alone has both.
                try await b.sync()
            }
            try b.decide(.keepTheOthers)
            try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-a, ask"], there)
        }
    }
}
