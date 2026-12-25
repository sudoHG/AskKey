import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The member list that each pass over the chain writes (credential-sync spec → Local storage).
extension SyncFreezeTests {
    private typealias Entry = SyncMemberList.Entry

    private func members(on mac: Mac) throws -> [String: Entry] {
        Dictionary(uniqueKeysWithValues: try mac.vault.syncMemberList().entries.map { ($0.name, $0) })
    }

    private func damageMembers(on mac: Mac) throws {
        try mac.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = 'members'"#)
        XCTAssertEqual(try mac.vault.syncMemberList(), SyncMemberList(), "it counts as empty")
    }

    func testTheMemberListHasEveryMacOfTheChainAndHowItLeft() async throws {
        let macs = try await library("A", "B", "C"), (a, b, c) = (macs[0], macs[1], macs[2])
        let founder = try a.admission
        XCTAssertEqual(try members(on: b).values.filter { $0.departure != nil || !$0.isOnPath }, [])
        try await a.remove(try b.admission)
        try await c.coordinator.refresh()
        // Its own append has read the Leave back, which ends its membership.
        try await c.leave()
        try await a.coordinator.refresh()
        let path = try await a.pass.chain.path
        func entry(_ mac: Mac, signer: SyncDigest?, _ departure: Entry.Departure?) throws -> Entry {
            let statement = try XCTUnwrap(path.first { try $0.digest == mac.admission })
            return Entry(library: Mac.libraryID, admission: statement.digest, device: mac.card.deviceID, name: mac.name,
                         admittedAt: statement.createdAt, position: statement.position, signer: signer, departure: departure, isOnPath: true)
        }
        let expected = [try entry(a, signer: nil, nil), try entry(b, signer: founder, .removed(by: founder)),
                        try entry(c, signer: founder, .left)]
        XCTAssertEqual(expected.map(\.position), [0, 1, 2])
        for mac in [a, c] { XCTAssertEqual(try mac.vault.syncMemberList().entries, expected, mac.name) }
        XCTAssertEqual(try a.vault.syncMemberList().name(of: b.admission), "B")

        // What this Mac wrote and read stays when its membership ends, and so do the names in it.
        XCTAssertEqual(try c.vault.syncBinding()?.state, .left)
        try c.vault.store.writeSyncTables { try $0.deleteIdentityState() }
        _ = try c.vault.beginSyncBinding(libraryID: Mac.id("another library"), userRecordName: Mac.account)
        XCTAssertEqual(try c.vault.syncMemberList().entries, expected)

        try damageMembers(on: a)
        try await a.coordinator.refresh()
        XCTAssertEqual(try a.vault.syncMemberList().entries, expected, "the next pass writes it anew")
    }

    /// C follows B's side, on which B adds and removes E and then removes A. Then it takes A's side.
    func testAChoiceAtAForkMovesTheMemberList() async throws {
        let sides = try await sides(), (a, b, c, e) = (sides.a, sides.b, sides.c, sides.e), d = try mac("D")
        let (ofA, founder, second) = (try a.admission, try a.admission, try b.admission)
        try await b.remove(e.admission)
        try await b.remove(ofA)
        try await c.coordinator.refresh()
        let left = try members(on: c)
        XCTAssertEqual(left["A"]?.departure, .removed(by: second))
        XCTAssertEqual(left["E"]?.departure, .removed(by: second))
        XCTAssertEqual(left["E"]?.isOnPath, true)

        let added = try await meet(sides) { try await $0.add(d) }
        XCTAssertEqual(try members(on: c)["D"]?.isOnPath, false, "the first statement of the other side is verified")
        XCTAssertEqual(try members(on: c)["A"]?.departure, .removed(by: second), "until the choice, the side that it follows")
        var shown = try c.vault.syncMembers()
        XCTAssertEqual(shown.entries.map(\.name), ["A", "B", "C", "E"])
        XCTAssertEqual(shown.notices, [.joined(try e.admission)])
        try await choose(added, on: c)
        shown = try c.vault.syncMembers()
        XCTAssertEqual(shown.entries.map(\.name), ["A", "B", "C", "D"])
        XCTAssertEqual(shown.notices, [.joined(added.digest)])
        for round in ["chosen", "written anew"] {
            let chosen = try members(on: c)
            XCTAssertEqual(chosen.keys.sorted(), ["A", "B", "C", "D", "E"], round)
            XCTAssertEqual(chosen["A"]?.departure, nil, round)
            XCTAssertEqual(chosen["D"]?.signer, founder, round)
            XCTAssertEqual(chosen["E"]?.departure, .removed(by: second), round)
            XCTAssertEqual(chosen.values.filter { !$0.isOnPath }.map(\.name), ["E"], round)
            try damageMembers(on: c)
            try await c.coordinator.refresh()
        }
    }

    /// B goes on along the branch that C rejected. Its last head is then no earlier than the end of C's own chain, and still
    /// not on it.
    func testAMemberOnTheRejectedBranchIsNotUpdated() async throws {
        let fork = try await forked(), (a, b, c) = (fork.a, fork.b, fork.c)
        func isBehind(_ mac: Mac) throws -> Bool { try c.vault.syncMembers().notUpdated.contains(mac.admission) }
        try await b.add(try mac("F"))
        insert(try await b.head())
        try await c.coordinator.refresh()
        XCTAssertFalse(try isBehind(b), "it knows more than C, until C has chosen")
        try await choose(fork.ofA, on: c, fetches: false)
        XCTAssertTrue(try isBehind(b))
        insert(try await a.head())
        try await c.coordinator.refresh()
        XCTAssertTrue(try isBehind(b))

        // B chooses as C did, and its next head says so.
        try await choose(fork.ofA, on: b)
        try await c.coordinator.refresh()
        try await b.coordinator.refresh()
        insert(try await b.head())
        try await c.coordinator.refresh()
        XCTAssertFalse(try isBehind(b))
    }
}
