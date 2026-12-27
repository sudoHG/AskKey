import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Two Macs have changed the list at once, above B's Add. Neither a merge nor a Leave gets through until the person has
/// chosen on this Mac (credential-sync spec → Enrollment pairing; Freeze and branch choice).
extension SyncMergeFlowTests {
    struct Fork {
        let c: Mac
        let add: SyncStatement
        let ofA: SyncStatement, ofC: SyncStatement
    }

    /// B was added and shows its plan, and then A and C each append, C before A. C does `ofC`.
    func forked(_ ofC: @escaping @MainActor (Mac, SyncStatement) async throws -> SyncStatement) async throws -> Fork {
        let c = try await beginByHand(others: ["C"])[0], a = a.mac, add = try await addByHand()
        insert(try await headOfA())
        try await pass(5 * 60)
        try assertItIsPlanned()
        try await c.coordinator.refresh()
        let (first, second) = try await fork(a, { try await a.rotate() }, { try await ofC(c, add) })
        return Fork(c: c, add: add, ofA: first, ofC: second)
    }

    private func branch(_ statement: SyncStatement) throws -> SyncForkBranch {
        guard case .forkOpen(let forks)? = join.state?.obstacle else { throw SyncCoordinatorError.changeNoLongerApplies }
        return try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == statement.digest })
    }

    /// Either side, and the library is read anew from it. What the state shows is what the chooser needs.
    func testAChoiceBeforeTheMerge() async throws {
        for isOfA in [true, false] {
            let fork = try await forked { c, _ in try await c.rotate() }, chosen = isOfA ? fork.ofA : fork.ofC, count = scans
            try await pass(5 * 60)
            let forks = try await b.sync.withCoordinator { try await $0.openForks }
            XCTAssertEqual(forks.first.map { Set($0.branches.map(\.child)) }, [fork.ofA.digest, fork.ofC.digest])
            try assertItIs(.reading, .forkOpen(forks))
            // After 1, 3 and 7 minutes. No scan ends it, and nobody is named for it.
            try await pass(15 * 60 - 1)
            XCTAssertEqual(scans, count + 4)
            try assertItIs(.reading, .forkOpen(forks))
            await assertThrows(SyncMergeError.changed) { try await self.join.merge(allowRemote: true) }
            try await relaunch()
            try assertItIs(.reading, .forkOpen(forks), "after a launch")

            try manage()
            for isDeclined in [true, false] {
                let hold = b.hold(.scanZone), side = try branch(chosen)
                do {
                    try await join.choose(side, using: isDeclined ? .deny : .allow)
                    XCTAssertFalse(isDeclined)
                } catch { XCTAssertTrue(isDeclined, "\(error)") }
                await hold.reached()
                try assertItIs(.reading, isDeclined ? .forkOpen(forks) : nil, "while it reads")
                await hold.release()
                try await rest()
            }
            try assertItIsPlanned(nil, "of A: \(isOfA)")
            try await relaunch()
            try assertItIsPlanned(nil, "the choice is kept")
            try manage()
            try await merge()
            for mac in [a.mac, fork.c] {
                try await mac.coordinator.refresh()
                let forks = try await mac.coordinator.openForks
                try await mac.coordinator.choose(try XCTUnwrap(forks.first?.branches.first { $0.child == chosen.digest }), using: .accepted)
            }
            for _ in 0..<2 {
                try await syncBoth()
                try await sync(fork.c)
            }
            try await assertBothShow(Self.shows("SYNTHETIC-A"))
            XCTAssertEqual(try fork.c.shown, try b.mac.shown)
        }
    }

    /// C has removed B on its side. If the person chooses that, the join is over.
    func testAChoiceOfASideWithoutThisMac() async throws {
        let fork = try await forked { c, add in try await c.remove(add.digest) }
        try await pass(5 * 60)
        let side = try branch(fork.ofC)
        XCTAssertFalse(side.members.contains { $0.digest == fork.add.digest })
        try await join.choose(side, using: .accepted)
        try await assertItEnded(.removed)
    }

    /// This Mac's Leave waits for the choice, and follows it at once.
    func testAChoiceWhileThisMacLeaves() async throws {
        let fork = try await forked { c, _ in try await c.rotate() }
        try await pass(5 * 60)
        try await join.cancel()
        try await rest()
        XCTAssertEqual(join.state?.step, .leaving)
        XCTAssertNil(try b.mac.stored)
        try await join.choose(try branch(fork.ofC), using: .accepted)
        try await assertItEnded(.left)
        try await fork.c.coordinator.refresh()
        let isListed = try await fork.c.pass.chain.state.isMember(fork.add.digest)
        XCTAssertFalse(isListed)
    }

    /// A has chosen its own side, and B the other one. A's head says nothing about B's library then, so B waits until A has
    /// changed the list there, or somebody has removed A.
    func testAHeadOfTheOtherSide() async throws {
        let fork = try await forked { c, _ in try await c.rotate() }
        // Seal it under the shared epoch so it opens after this Mac chooses C, while it still names A's rejected side.
        insert(try await a.mac.head(Self.headCounter + 1, at: fork.ofA.position, digest: fork.ofA.digest, epoch: 1))
        try await pass(5 * 60)
        try await join.choose(try branch(fork.ofC), using: .accepted)
        try await rest()
        try assertItIs(.reading)
        let count = scans
        try await pass(Self.hour)
        try assertItIs(.missingChanges(from: "A"))
        XCTAssertEqual(scans, count)
        try await fork.c.coordinator.refresh()
        try await fork.c.coordinator.choose(try await fork.c.coordinator.openForks[0].branches.first { $0.child == fork.ofC.digest }!, using: .accepted)
        try await fork.c.remove(a.mac.admission)
        insert(try await fork.c.head(2_000, listing: fork.c.listed))
        try await pass(5 * 60)
        try assertItIsPlanned()
    }
}
