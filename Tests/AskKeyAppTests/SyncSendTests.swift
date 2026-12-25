import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The send cycle over real Vaults and one server (credential-sync spec → Sending): what goes, when, and in which order.
/// Its outcomes are in `SyncSendTests+Outcomes.swift`, what a save replaces in `+Replacing`, this Mac's head in `+Heads`,
/// and a cycle that stops in `+Stops`. Synthetic values only.
final class SyncSendTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// Nothing goes, and the queue is as it was.
    func assertNothingGoes(_ mac: Mac, _ log: SyncSendLog, _ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        log.clear()
        let goesOn = try await mac.coordinator.sendBatch()
        XCTAssertFalse(goesOn, message, file: file, line: line)
        XCTAssertEqual(log.batches, [], message, file: file, line: line)
        XCTAssertEqual(log.reads, [], message, file: file, line: line)
        XCTAssertFalse(try mac.isIdle, message, file: file, line: line)
    }

    // MARK: What goes

    /// Each kind of change that a person makes here is on the other Mac after one cycle and one fetch, and nothing stays
    /// in the queue.
    func testEveryKindOfChangeReachesTheOtherMac() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let steps: [(what: String, change: (Mac) throws -> Void, credentials: [String])] = [
            ("create", { try $0.create("SYNTHETIC-ONE") }, ["SYNTHETIC-ONE = synthetic-value, ask"]),
            ("edit", { try $0.change("SYNTHETIC-ONE", to: "synthetic-second") }, ["SYNTHETIC-ONE = synthetic-second, ask"]),
            ("allow", { try $0.set("SYNTHETIC-ONE", .allowed) }, ["SYNTHETIC-ONE = synthetic-second, allowed"]),
            ("hide", { try $0.set("SYNTHETIC-ONE", .hidden) }, ["SYNTHETIC-ONE = synthetic-second, hidden"]),
            ("recycle", { try $0.recycle("SYNTHETIC-ONE") }, ["SYNTHETIC-ONE = synthetic-second, hidden (deleted)"]),
            ("restore", { try $0.restore("SYNTHETIC-ONE") }, ["SYNTHETIC-ONE = synthetic-second, hidden"]),
            // The other Mac keeps it in its Recycle Bin.
            ("delete", { try $0.delete("SYNTHETIC-ONE") }, []),
            ("another", { try $0.create("SYNTHETIC-TWO", permission: .hidden) }, ["SYNTHETIC-TWO = synthetic-value, hidden"])
        ]
        for (index, step) in steps.enumerated() {
            let writer = macs[index % 2], other = macs[1 - index % 2]
            try step.change(writer)
            try await writer.sync()
            XCTAssertTrue(try writer.isIdle, step.what)
            try await other.sync()
            for mac in macs {
                let left = try mac.credentials.filter { index < 6 || !$0.hasSuffix("(deleted)") }
                XCTAssertEqual(left, step.credentials, "\(step.what) on \(mac.name)")
            }
        }
        try a.create("SYNTHETIC-THREE", group: "SYNTHETIC-GROUP")
        try a.vault.createCredentialGroup("SYNTHETIC-OTHER", using: .accepted)
        let both = ["SYNTHETIC-THREE = synthetic-value, ask", "SYNTHETIC-TWO = synthetic-value, hidden"]
        try await assertSame(macs, both + ["group SYNTHETIC-GROUP", "group SYNTHETIC-OTHER"])
        try b.vault.deleteCredentialGroup("SYNTHETIC-GROUP", using: .accepted)
        try await assertSame(macs, both + ["group SYNTHETIC-OTHER"])
    }

    /// Deletions and restrictions first, then the rest, the smallest first in each, as many as a batch takes, and a body
    /// in an asset alone and after this Mac's head.
    func testTheOrderOfOneCycle() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        let small = "synthetic-value", middle = String(repeating: "m", count: 100_000)
        for (name, value) in [("small", small), ("middle", middle), ("large", small), ("hide small", small), ("hide middle", middle),
                              ("gone", small)] {
            try a.create("SYNTHETIC-\(name)", value)
        }
        try await assertSame(macs)
        let log = try await a.logged(), gone = try name(a, "SYNTHETIC-gone")
        try a.change("SYNTHETIC-large", to: large())
        try a.change("SYNTHETIC-middle", to: middle + "m")
        try a.change("SYNTHETIC-small", to: "synthetic-second")
        try a.set("SYNTHETIC-hide middle", .hidden)
        try a.set("SYNTHETIC-hide small", .hidden)
        try a.delete("SYNTHETIC-gone")
        a.clock.advance(by: 60)
        let turns = try await a.send()
        // The deletion and the small Hide have the same size.
        let first = Set([gone, try name(a, "SYNTHETIC-hide small")])
        let batches = log.batches.map { $0.saves.map(\.name) }
        XCTAssertEqual(Set(batches[0].prefix(2)), first)
        XCTAssertEqual(batches[0].dropFirst(2), [try name(a, "SYNTHETIC-hide middle"), try name(a, "SYNTHETIC-small"), try name(a, "SYNTHETIC-middle")])
        XCTAssertEqual(batches.dropFirst(), [[.head(a.member.headID)], [try name(a, "SYNTHETIC-large")]])
        XCTAssertEqual(turns, 4)
        XCTAssertFalse(log.batches.contains { $0.atomic })
        XCTAssertEqual(log.reads, [])
        try await assertSame(macs)
    }

    /// Before the last fetch is applied, in a library whose chain does not allow it, or after another account, nothing
    /// goes, and it goes once it may.
    func testNothingGoesBeforeAnAppliedFetch() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged()
        try a.create("SYNTHETIC-ONE")

        try await a.relaunch()
        try await assertNothingGoes(a, log, "no fetch of this run")
        a.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await a.coordinator.refresh() }
        try await assertNothingGoes(a, log, "the fetch ended early")
        try a.fail(Mac.id("bad"))
        insert(try await b.item(Mac.id("bad"), [(b, 1)], "SYNTHETIC-BAD"))
        try await a.coordinator.refresh()
        try await assertNothingGoes(a, log, "a record of it is not processed")
        try a.repair(Mac.id("bad"))
        try await a.coordinator.refresh()
        a.reopenGate()
        try await assertNothingGoes(a, log, "the gate closed since")
        try await a.coordinator.refresh()
        a.vault.deviceAccess.invalidateAccount()
        await assertThrows(SyncTransportError.stalePermit) { try await a.coordinator.sendBatch() }
        a.openGate(account: "synthetic-other")
        await assertThrows(SyncTransportError.stalePermit) { try await a.coordinator.sendBatch() }
        XCTAssertEqual(log.batches, [])
        a.openGate()
        try await assertSame(macs, ["SYNTHETIC-BAD = synthetic-value, ask", "SYNTHETIC-ONE = synthetic-value, ask"])
    }

    /// A frozen Mac sends what only restricts, and neither content, nor what was built before the freeze, nor its head.
    /// The rest, the head included, goes once the freeze ends. It is the same whatever froze it.
    func testAFrozenMacSendsOnlyRestrictions() async throws {
        let evidence: [(SyncFreezeReason, (Mac) async throws -> SyncFetchedRecord)] = [
            (.differs, { try await $0.head(1_000, at: 1, digest: Mac.digest("other")) }),
            (.ahead, { try await $0.head(1_000, at: 9, digest: Mac.digest("other")) }),
            (.unopened, { try await $0.head(1_000, epoch: 3) })
        ]
        for (reason, head) in evidence {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            for name in ["edit", "hide", "both", "gone"] { try a.create("SYNTHETIC-\(name)", permission: .allowed) }
            try await assertSame(macs)
            let log = try await a.logged()
            // Built, and never answered.
            try a.change("SYNTHETIC-edit", to: "synthetic-second")
            a.transport.failNext(.send, with: .timedOut)
            try await a.send()
            XCTAssertEqual(try a.vault.syncBuiltVersions().count, 1)

            insert(try await head(b))
            a.clock.advance(by: 60)
            try a.set("SYNTHETIC-hide", .hidden)
            try a.set("SYNTHETIC-both", .hidden)
            try a.change("SYNTHETIC-both", to: "synthetic-third")
            try a.create("SYNTHETIC-new")
            let names = try ["edit", "hide", "both", "gone", "new"].map { try self.name(a, "SYNTHETIC-\($0)") }
            try a.delete("SYNTHETIC-gone")
            log.clear()
            try await a.sync()
            let status = try await a.status
            XCTAssertEqual(status.freeze, reason)
            XCTAssertEqual(log.batches.count, 1, "\(reason)")
            XCTAssertEqual(Set(log.items.flatMap { $0 }), Set(names[1...3]))
            XCTAssertEqual(log.headCount, 0)
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials.filter { !$0.hasSuffix("(deleted)") },
                           ["SYNTHETIC-both = synthetic-value, hidden", "SYNTHETIC-edit = synthetic-value, allowed",
                            "SYNTHETIC-hide = synthetic-value, hidden"])

            insert(try await b.head(1_001))
            log.clear()
            try await a.sync()
            let isFrozen = await a.coordinator.isFrozen
            XCTAssertFalse(isFrozen)
            // The frozen Mac could say only that the last of the restricted ones is in the Recycle Bin.
            XCTAssertEqual(Set(log.items.flatMap { $0 }), Set([names[0]] + names[2...]))
            XCTAssertEqual(log.headCount, 1)
            try await assertSame(macs, ["SYNTHETIC-both = synthetic-third, hidden", "SYNTHETIC-edit = synthetic-second, allowed",
                                        "SYNTHETIC-hide = synthetic-value, hidden", "SYNTHETIC-new = synthetic-value, ask"], "\(reason)")
        }
    }

    /// A removed Mac sends nothing more, and neither does one whose chain needs an update.
    func testAMacWhoseChainDoesNotAllowItSendsNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged()
        try a.create("SYNTHETIC-ONE")
        var newer = try record(try await b.rotate().recordName)
        newer.formatVersion = 2
        insert(newer)
        try await a.coordinator.refresh()
        try await assertNothingGoes(a, log, "it needs an update")
        newer.formatVersion = 1
        insert(newer)
        try await b.remove(a.admission)
        log.clear()
        try await a.coordinator.refresh()
        let goesOn = try? await a.coordinator.sendBatch()
        XCTAssertNotEqual(goesOn, true)
        XCTAssertEqual(log.batches, [])
    }

    // MARK: A founder's upload

    /// Everything goes under epoch 1, two hundred records at a time. The status counts what CloudKit has.
    func testAFoundersUpload() async throws {
        let a = try mac("A"), count = 230
        try a.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .accepted)
        var bindings: [SyncPermissionBinding] = []
        for index in 0..<count {
            let id = try a.vault.createTextCredential(.init(name: "SYNTHETIC-\(index)", value: "synthetic-value", groupName: "SYNTHETIC-GROUP"),
                                                      using: .accepted).id
            bindings.append(.init(credentialID: id, itemID: .random(), binding: .local))
        }
        try a.begin()
        try await a.coordinator.found(a.member, approvedBy: try await a.grant(.found(a.member)))
        try a.vault.initializeSyncPermissions(libraryID: Mac.libraryID, allowRemote: true, bindings: bindings)
        let log = try await a.logged(isFresh: true)
        var progress: [[Int]] = []
        repeat {
            let status = try await a.status
            progress.append([status.confirmedCount, status.itemCount, status.waitingCount])
        } while try await a.coordinator.sendBatch()
        XCTAssertEqual(progress, [[0, 231, 231], [200, 231, 31], [231, 231, 0], [231, 231, 0]])
        XCTAssertEqual(log.batches.map(\.saves.count), [200, 31, 1])
        XCTAssertTrue(log.batches.allSatisfy { $0.saves.allSatisfy { $0.epoch == 1 && $0.systemFields == nil } })

        let b = try mac("B")
        try await a.add(b)
        try await b.join(addedBy: a)
        XCTAssertEqual(try b.credentials.count, count)
        XCTAssertEqual(try b.vault.listCredentialGroups(), ["SYNTHETIC-GROUP"])
    }

    /// A record that times out every time holds up neither the others nor a statement. It is an upload, so it is tried once
    /// an hour, after a scheduled fetch.
    func testARecordThatAlwaysTimesOutHoldsNothingUp() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged()
        try a.create("SYNTHETIC-LARGE", large())
        let slow = try name(a, "SYNTHETIC-LARGE")
        let transport = a.transport!
        log.onSend { if $0.saves.contains(where: { $0.name == slow }) { transport.failNext(.send, with: .timedOut) } }
        for round in 1...3 {
            if round > 1 {
                a.clock.advance(by: 3_599)
                try await a.sync()
                XCTAssertEqual(log.items.count { $0 == [slow] }, round - 1, "not within the hour")
                a.clock.advance(by: 1)
            }
            try a.create("SYNTHETIC-\(round)")
            try await a.coordinator.refresh()
            try await a.send()
            XCTAssertEqual(log.items.count { $0 == [slow] }, round)
            let status = try await a.status
            XCTAssertEqual(status.notSynced.map(\.value), [.timedOut])
            XCTAssertEqual(status.notSynced.map(\.key), [try a.credentialID(try a.item("SYNTHETIC-LARGE"))])
            XCTAssertEqual([status.waitingCount, status.confirmedCount, status.itemCount], [1, round, round + 1])
            // A change starts a cycle, and its fetch is not the scheduled one.
            try a.create("SYNTHETIC-\(round) at once")
            try a.recycle("SYNTHETIC-\(round) at once")
            try await a.coordinator.refresh(beforeSend: true)
            try await a.send()
            XCTAssertEqual(log.items.count { $0 == [slow] }, round)
            try a.delete("SYNTHETIC-\(round) at once")
            try await a.send()
            try await a.rotate()
            try await b.sync()
            XCTAssertEqual(try b.credentials.count, round)
        }
        log.onSend(nil)
        a.clock.advance(by: 3_600)
        try await assertSame(macs)
        XCTAssertEqual(try b.credentials.count, 4)
    }
}
