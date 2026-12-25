import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A re-seal that stops anywhere or fails, and a choice at a fork after one.
extension SyncRetirementTests {
    /// A and B with a second epoch. The next fetch of A retires the first one.
    private func ready() async throws -> [Mac] {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        try a.create(Self.one)
        try await settle(macs)
        try await rotate(by: a)
        for mac in macs {
            mac.clock.advance(by: 60)
            try await mac.sync()
        }
        let held = try await held(by: a)
        XCTAssertEqual(held, [1, 2])
        return macs
    }

    /// The App stops after each commit of that fetch in turn, or the gate closes there. A has the old envelopes or the new
    /// one, never fewer keys than it needs, and ends where an undisturbed one does.
    func testAStopOnEachSideOfTheReseal() async throws {
        let undisturbed = try await ready()[0], counting = SyncCommitObserver()
        try undisturbed.observe(counting)
        try await undisturbed.coordinator.refresh()
        try undisturbed.stopObserving(counting)
        try await assertHolds([2], undisturbed)
        var seen = Set<[UInt32]>()
        for closesTheGate in [false, true] {
            for last in 0..<counting.count {
                try await startOver()
                let macs = try await ready(), a = macs[0], access = a.vault.deviceAccess
                let what = "\(closesTheGate ? "closed" : "stopped") after \(last) commits"
                let observer = closesTheGate ? SyncCommitObserver { if $0 == last { access.invalidateAccount() } } : .init(allowing: last)
                try a.observe(observer)
                do { try await a.coordinator.refresh() } catch {}
                try a.stopObserving(observer)
                let epochs = Set(try await stored(by: a).flatMap { $0 }).sorted()
                XCTAssertTrue([[1, 2], [2]].contains(epochs), what)
                seen.insert(epochs)
                if closesTheGate { a.openGate() } else { try await a.relaunch() }
                try await a.coordinator.refresh()
                try await assertHolds([2], a, what)
                try await settle(macs, Self.shown, what)
                try await rotate(by: macs[1])
                try await settle(macs, Self.shown, what)
                for mac in macs { try await assertHolds([3], mac, what) }
            }
        }
        XCTAssertEqual(seen, [[1, 2], [2]], "a stop on each side of the re-seal")
    }

    /// A re-seal that this Mac cannot open again is not stored, and one is made at the next fetch.
    func testAResealThatDoesNotOpenIsNotStored() async throws {
        let macs = try await ready(), a = macs[0], b = macs[1], pass = try await a.pass
        XCTAssertThrowsError(try pass.reseal(without: [1], identity: b.identity))
        XCTAssertNoThrow(try pass.reseal(without: [1], identity: a.identity))
        let held = try await held(by: a)
        XCTAssertEqual(held, [1, 2])
    }

    /// A frozen Mac retires nothing, and nor does one whose last fetch was not complete.
    func testAFrozenMacRetiresNothing() async throws {
        let macs = try await ready(), a = macs[0], b = macs[1]
        let counter = try XCTUnwrap(a.keptHead(b.admission)).counter
        insert(try await b.head(counter + 100, at: 1, digest: Mac.digest("other")))
        try await a.coordinator.refresh()
        let isFrozen = await a.coordinator.isFrozen
        XCTAssertTrue(isFrozen)
        var held = try await held(by: a)
        XCTAssertEqual(held, [1, 2])
        insert(try await b.head(counter + 101))
        a.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await a.coordinator.refresh() }
        held = try await self.held(by: a)
        XCTAssertEqual(held, [1, 2])
        try await a.coordinator.refresh()
        try await assertHolds([2], a)
    }

    /// The person chooses a branch that starts before the statement of the re-seal. What the re-seal holds of the other
    /// branch's epoch is gone with it, and none of the statements that it stands for is missed. Both branches have a third
    /// epoch, so the records under that of the one left are saved again after the next.
    func testAChoiceBelowTheReseal() async throws {
        let (macs, id) = try await retired("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], server = server, vault = a.vault
        let known = Set(server.records(in: Mac.libraryID).map(\.name)), target = try b.admission
        server.withhold(from: "B") { !known.contains($0) || $0 == SyncRecordName.tip.text }
        try await a.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
        try await settle([a, c], Self.shown)
        for mac in [a, c] { try await assertHolds([3], mac) }
        let left = try await c.pass.keyring.epochKeys[3]
        server.ignoresChangeTags = true
        let taken = try await b.add(try mac("D"), holding: [2])
        server.ignoresChangeTags = false
        try await c.coordinator.refresh()
        let forks = try await c.coordinator.openForks
        try await c.coordinator.choose(try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == taken.digest }), using: .allow)
        try await c.sync()
        let pass = try await c.pass
        XCTAssertEqual(pass.chain.path.suffix(2).map(\.kind), [.add, .rotate])
        XCTAssertEqual(pass.missingEnvelopes, [])
        XCTAssertTrue(pass.allowsBuilding)
        XCTAssertEqual(pass.keyring.epochKeys.keys.sorted(), [3])
        XCTAssertNotEqual(pass.keyring.epochKeys[3], left)
        XCTAssertEqual(pass.retired, [1, 2])
        try await assertHolds([3], c)
        try await rotate(by: c)
        try await settle([c], Self.shown)
        let saved = try record(.item(id)), there = try await onServer(id, for: c)
        XCTAssertEqual(saved.epoch, 4)
        XCTAssertNotNil(there)
    }

    /// The last head of a member that follows the branch not chosen shows an epoch of that one, which says nothing about
    /// the one that it writes under here.
    func testAHeadOfTheBranchNotChosenShowsNothing() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], server = server
        try a.create(Self.one)
        try await settle(macs)
        let known = Set(server.records(in: Mac.libraryID).map(\.name))
        server.withhold(from: "B") { !known.contains($0) || $0 == SyncRecordName.tip.text }
        try await rotate(by: a)
        for mac in [a, c] { try await mac.sync() }
        server.ignoresChangeTags = true
        let taken = try await rotate(by: b)
        server.ignoresChangeTags = false
        try await c.coordinator.refresh()
        let forks = try await c.coordinator.openForks
        try await c.coordinator.choose(try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == taken.digest }), using: .allow)
        insert(try await b.head(100))
        for _ in 0..<3 {
            try await c.sync()
            c.clock.advance(by: 300)
        }
        let status = try await c.status, held = try await held(by: c)
        XCTAssertEqual(status.membersBehind, [try a.admission])
        XCTAssertEqual(held, [1, 2])
    }
}
