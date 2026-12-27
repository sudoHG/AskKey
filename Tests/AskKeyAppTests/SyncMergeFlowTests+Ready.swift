import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// When the library can be planned, and what B does until then (credential-sync spec → Joining and the merge plan,
/// *planning*). What A and the others send is the test's.
extension SyncMergeFlowTests {
    /// How B finds out that a cause is gone: it asks for the heads that it waits for with the tip, or it scans again.
    private enum Wait { case asks, scans }

    /// The Add is there, and the library is not. B says why, plans nothing, and names A after ten minutes unless `names` is
    /// nil. Within an hour it goes on by itself once `repair` has ended the cause.
    private func assertItIsNotReady(_ name: String, _ wait: Wait, _ obstacle: SyncJoinObstacle? = nil, names: String? = "A",
                                    line: UInt = #line, _ spoil: () async throws -> Void, repair: () async throws -> Void) async throws {
        try await addByHand()
        try await spoil()
        try await assertItWaitsForTheLibrary(name, wait, obstacle, names: names, line: line)
        try await repair()
        try await pass(10 * 60, line: line)
        try assertItIsPlanned(nil, name, line: line)
    }

    private func assertItWaitsForTheLibrary(_ name: String, _ wait: Wait, _ obstacle: SyncJoinObstacle? = nil, names: String? = "A",
                                            line: UInt = #line) async throws {
        try await pass(5 * 60, line: line)
        try assertItIs(.reading, obstacle, name, line: line)
        XCTAssertEqual(try stored?.enrollment.state, .pendingMerge, name, line: line)
        let count = scans, requests = requests
        try await pass(Self.hour, line: line)
        try assertItIs(names.map(SyncJoinState.Step.missingChanges) ?? .reading, obstacle, name, line: line)
        XCTAssertNil(try b.mac.vault.syncMergeDigests(), name, line: line)
        // After 1, 3, 7, 15, and then every ten minutes; or none, however long it waits.
        XCTAssertEqual(scans - count, wait == .scans ? 8 : 0, name, line: line)
        if wait == .asks { XCTAssertEqual(self.requests - requests, 12, name, line: line) }
        XCTAssertEqual(b.log.count(.send), 0, name, line: line)
    }

    private func delete(_ name: SyncRecordName) { server.deleteRecord(named: name.text, in: Mac.libraryID) }

    // MARK: A's head

    /// Without the head that the Add names nobody can tell whether everything is there.
    func testAHeadThatIsMissing() async throws {
        try await beginByHand()
        try await assertItIsNotReady("none", .asks) { delete(.head(a.mac.member.headID)) } repair: { insert(try await headOfA()) }

        try await beginByHand()
        try await assertItIsNotReady("from before the Add", .asks) { insert(try await headOfA(Self.headCounter - 1)) } repair: {
            insert(try await headOfA())
        }

        try await beginByHand()
        try await assertItIsNotReady("damaged", .asks) {
            var head = try await headOfA()
            head.body = Data("synthetic".utf8)
            insert(head)
        } repair: { insert(try await headOfA()) }

        try await beginByHand()
        try await assertItIsNotReady("newer", .asks, .needsUpdate) {
            var head = try await headOfA()
            head.formatVersion += 1
            insert(head)
        } repair: { insert(try await headOfA()) }
    }

    /// A launch and a wake ask for it at once, and an open window every ten seconds.
    func testWhatAsksForTheHead() async throws {
        for way in ["launch", "wake", "window"] {
            try await beginByHand()
            try await addByHand()
            try await pass(5 * 60 + 60)
            try assertItIs(.reading, nil, way)
            insert(try await headOfA())
            switch way {
            case "launch": try await relaunch()
            case "wake":
                b.devices.screenDidUnlockOrWake()
                try await rest()
            default:
                join.isWatched = true
                try await rest()
                try await pass(10)
            }
            try assertItIsPlanned(nil, way)
        }
    }

    // MARK: What the head lists

    /// Every version that it lists has to be there: the very one or a later one, and as the credential itself.
    func testAVersionThatIsMissing() async throws {
        for name in ["none", "older", "only as a branch", "set aside", "damaged"] {
            try await beginByHand()
            let mac = a.mac, item = try mac.item("SYNTHETIC-A"), old = try record(.item(item))
            try mac.change("SYNTHETIC-A", to: "synthetic-edit")
            try await mac.sync()
            let good = try record(.item(item))
            try await assertItIsNotReady(name, .scans) {
                insert(try await headOfA())
                switch name {
                case "none": delete(.item(item))
                case "older": insert(old)
                case "damaged":
                    var record = good
                    record.body = Data("synthetic".utf8)
                    insert(record)
                case "only as a branch":
                    delete(.item(item))
                    insert(try await mac.sealed(try mac.version(Mac.id("branch"), [(mac, 900)], kind: .branch, origin: item,
                                                                content: Mac.content("SYNTHETIC-A", "synthetic-edit"))))
                default:
                    // The head lists this exact version, but another Mac signed it in A's name.
                    let other = try self.mac("X")
                    let version = try await SyncItemVersion.make(
                        kind: .credential, libraryID: Mac.libraryID, itemID: item, originID: nil, writerAdmission: mac.admission, firstEpoch: 1,
                        writtenAt: mac.clock.now(), vector: .init([mac.identity.deviceID: 900, other.identity.deviceID: 1]), resolves: [],
                        contentFormat: 1, content: Mac.content("SYNTHETIC-A"), identity: other.identity)
                    insert(try await mac.sealed(version))
                    insert(try await headOfA(listing: [.init(itemID: item, vector: version.vector, digest: version.digest)]))
                }
            } repair: {
                insert(good)
                if name == "set aside" { insert(try await headOfA(Self.headCounter + 1)) }
            }
            XCTAssertEqual(join.plan?.addedHere, 1, name)
        }
    }

    /// A version above the listed one will do: A had changed it once more before B looked.
    func testALaterVersionThanTheListedOne() async throws {
        try await beginByHand()
        let listed = try a.mac.listed
        try a.mac.change("SYNTHETIC-A", to: "synthetic-edit")
        try await a.mac.sync()
        try await addByHand()
        insert(try await headOfA(listing: listed))
        try await pass(5 * 60)
        try assertItIsPlanned()
    }

    // MARK: The chain

    /// B follows the chain to its end, with every key, and no head speaks against it.
    func testAChainThatIsNotWhole() async throws {
        try await beginByHand()
        var good: SyncFetchedRecord!
        try await assertItIsNotReady("a statement that needs an update", .scans, .needsUpdate, names: nil) {
            good = try record(try await a.mac.rotate().recordName)
            var newer = good!
            newer.formatVersion += 1
            insert(newer)
            insert(try await headOfA())
        } repair: { insert(good) }

        for older in [false, true] {
            try await beginByHand()
            try await assertItIsNotReady("an epoch without its key, older head: \(older)", .scans) {
                // An older head still opens, so only the missing envelope keeps the merge closed.
                let before = try await headOfA()
                good = try record(try await a.mac.rotate().recordName)
                var empty = good!
                empty.envelopes = nil
                insert(empty)
                insert(older ? before : try await headOfA())
            } repair: { insert(good) }
        }

        try await beginByHand()
        try await assertItIsNotReady("A's head has another chain", .scans) {
            insert(try await a.mac.head(Self.headCounter, listing: a.mac.listed, at: 1, digest: Mac.digest("other")))
        } repair: { insert(try await headOfA(Self.headCounter + 1)) }

        try await beginByHand()
        try await assertItIsNotReady("a statement whose row does not open here", .scans) {
            let head = try await headOfA(), name = try await a.mac.rotate().recordName.text
            insert(head)
            try b.mac.write("""
                CREATE TRIGGER synthetic_damage AFTER INSERT ON sync_inbound WHEN NEW.record_name = '\(name)'
                BEGIN UPDATE sync_inbound SET sealed = x'00' WHERE sequence = NEW.sequence; END
                """)
        } repair: { try b.mac.write("DROP TRIGGER synthetic_damage") }

        let c = try await beginByHand(others: ["C"])[0]
        try await assertItIsNotReady("another member's head is ahead", .scans, names: "C") {
            insert(try await headOfA())
            insert(try await c.head(2_000, at: 9, digest: Mac.digest("other")))
        } repair: { insert(try await c.head(2_001)) }
    }

    /// The plan was there, and then comes a statement that only an update reads. B says so, and has no plan any more. Whoever
    /// saw the first one is told that the next one is another.
    func testAStatementThatNeedsAnUpdateAfterThePlan() async throws {
        for isWatched in [false, true] {
            try await beginPlanning()
            join.isWatched = isWatched
            let statement = try await rotate(), good = try record(statement.recordName)
            var newer = good
            newer.formatVersion += 1
            insert(newer)
            try await pass(5 * 60)
            try assertItIs(.reading, .needsUpdate)
            await assertThrows(SyncMergeError.changed) { try await self.join.merge(allowRemote: true) }
            XCTAssertEqual(b.prompts, 1, "nobody is asked without a plan")
            insert(good)
            try await pass(10 * 60)
            try assertItIsPlanned(nil, "watched: \(isWatched)", isChanged: isWatched)
            try await merge()
        }
    }

    /// Nothing is planned from a scan that ended early, though what it staged would do. After a relaunch B has only that.
    func testAScanThatEndsEarly() async throws {
        for pages in 0...2 {
            try await beginPlanning()
            await quit()
            b.prepare {
                $0.pageSize = 3
                $0.failNext(.scanZone, with: .other, after: pages)
            }
            await b.launch()
            try await rest()
            try assertItIs(.reading, .failed(.other), "\(pages) pages")
            try await pass(60)
            try assertItIsPlanned(nil, "\(pages) pages")
        }
    }

    // MARK: Without A

    /// A is no member any more. Its final head says what the library holds, or else the head of any Mac that knows of B's
    /// Add. Without another member there is nobody to wait for.
    func testWithoutTheMacThatAddedThisOne() async throws {
        // C has removed A, and its head is from before B's Add.
        var c = try await beginByHand(others: ["C"])[0]
        try c.create("SYNTHETIC-C")
        try await c.sync()
        let old = try record(.head(c.member.headID))
        try await assertItIsNotReady("A was removed", .asks, names: "C") {
            try await c.coordinator.refresh()
            try await c.remove(a.mac.admission)
            insert(old)
        } repair: { insert(try await c.head(2_000, listing: c.listed)) }
        XCTAssertEqual(join.plan?.addedHere, 1, "of C, and A's is held")
        XCTAssertEqual(join.plan?.removedMacChanges, 1)

        // The same, and then C has left.
        for hasHead in [true, false] {
            c = try await beginByHand(others: ["C"])[0]
            try await addByHand()
            try await c.coordinator.refresh()
            try await c.remove(a.mac.admission)
            if hasHead {
                try await c.leave(naming: try await c.coordinator.saveHead())
            } else {
                try await c.leave()
                delete(.head(c.member.headID))
            }
            try await pass(5 * 60)
            try assertItIsPlanned(nil, "both have gone, with a head: \(hasHead)")
            try await merge()
        }
    }

    /// Two members are left, and both know of B's Add. Each lists something that is not here, and once one of them has all of
    /// its list here, that is enough.
    func testTheHeadsOfTwoOtherMembers() async throws {
        let macs = try await beginByHand(others: ["C", "D"]), (c, d) = (macs[0], macs[1])
        let lost = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-LOST")).listing
        let first = try c.admission < d.admission ? c : d
        try await assertItIsNotReady("neither has all of it here", .scans, names: first.name) {
            try await c.coordinator.refresh()
            try await c.remove(a.mac.admission)
            try await d.coordinator.refresh()
            for mac in macs { insert(try await mac.head(2_000, listing: mac.listed + [lost])) }
        } repair: { insert(try await d.head(2_001, listing: d.listed)) }
        try await merge()
    }

    /// A has left. Its final head lists what it had, and B waits for that as it would for A.
    func testTheFinalHeadOfTheMacThatAddedThisOne() async throws {
        for hasHead in [true, false] {
            let c = try await beginByHand(others: ["C"])[0]
            try await addByHand()
            let item = try record(.item(a.mac.item("SYNTHETIC-A"))), final = try await a.mac.coordinator.saveHead()
            try await a.mac.leave(naming: final)
            delete(.item(try a.mac.item("SYNTHETIC-A")))
            if !hasHead { delete(.head(final.headID)) }
            // Without it only C can say what there is, once it knows of B.
            try await assertItWaitsForTheLibrary("A has left, with its head: \(hasHead)", hasHead ? .scans : .asks, names: hasHead ? "A" : "C")
            insert(item)
            if !hasHead {
                try await c.coordinator.refresh()
                insert(try await c.head(2_000, listing: c.listed))
            }
            try await pass(10 * 60)
            try assertItIsPlanned(nil, "with its head: \(hasHead)")
            // Without its final head, nobody can tell yet whether A had that credential when it left.
            XCTAssertEqual(join.plan?.addedHere, hasHead ? 1 : 0)
        }
    }

    /// A remaining member's newer head cannot excuse a version the departed adder's final head lists.
    func testTheFinalHeadOfTheAdderTakesPrecedence() async throws {
        let c = try await beginByHand(others: ["C"])[0]
        try await addByHand()
        try await c.coordinator.refresh()
        insert(try await c.head(2_000, listing: []))
        let item = try record(.item(a.mac.item("SYNTHETIC-A"))), final = try await a.mac.coordinator.saveHead()
        try await a.mac.leave(naming: final)
        delete(.item(try a.mac.item("SYNTHETIC-A")))

        try await assertItWaitsForTheLibrary("the adder's final head is authoritative", .scans)
        insert(item)
        try await pass(10 * 60)
        try assertItIsPlanned()
        XCTAssertEqual(join.plan?.addedHere, 1)
    }

    // MARK: Planned all the same

    /// What only an update reads, what is held and what waits for a Rotate is all there, and a statement that nobody can
    /// place keeps no Mac out.
    func testWhatNeedsNoWait() async throws {
        try await beginByHand(["SYNTHETIC-A", "SYNTHETIC-B"])
        try await addByHand()
        var newer = try record(.item(a.mac.item("SYNTHETIC-A")))
        newer.formatVersion += 1
        insert(newer)
        insert(try await headOfA())
        try await pass(5 * 60)
        try assertItIsPlanned(nil, "a newer item")
        XCTAssertEqual(join.plan?.newerRecords, 1)
        XCTAssertEqual(join.plan?.addedHere, 1)

        for isRemoved in [true, false] {
            let c = try await beginByHand(others: ["C"])[0], version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-C"))
            insert(try await c.sealed(version))
            try await addByHand()
            XCTAssertTrue(try a.mac.listed.contains(version.listing))
            let head = try await headOfA()
            if isRemoved { try await a.mac.remove(c.admission) } else {
                try await c.coordinator.refresh()
                try await c.leave()
            }
            insert(head)
            try await pass(5 * 60)
            try assertItIsPlanned(nil, "of a Mac that was removed: \(isRemoved)")
            XCTAssertEqual(join.plan?.addedHere, 1)
        }

        let c = try await beginByHand(others: ["C"])[0]
        try await addByHand()
        try await c.coordinator.refresh()
        let chain = try await c.pass.chain, key = try await c.pass.keyring.membershipKey
        let orphan = try await SyncStatement.make(
            libraryID: Mac.libraryID, position: chain.state.position + 2, predecessor: Mac.digest("nobody's"), signer: c.admission,
            createdAt: c.clock.now(), body: .leave(.leaveSync, finalHead: nil), envelopes: [], recoveryEnvelope: nil, identity: c.identity,
            approvalReason: "synthetic")
        insert(SyncFetchedRecord(
            type: .member, name: orphan.recordName.text, formatVersion: 1, epoch: 0,
            body: try orphan.sealed(membershipRecordKey: SyncKeys.membershipRecordKey(membershipKey: key, libraryID: Mac.libraryID)),
            systemFields: Data()))
        try await a.mac.remove(c.admission)
        insert(try await headOfA(listing: a.mac.listed))
        try await pass(5 * 60)
        try assertItIsPlanned(nil, "a statement of a Mac that was removed")
        let mayStillGrow = try await b.sync.withCoordinator { await $0.pass?.mayStillGrow }
        XCTAssertEqual(mayStillGrow, true)
        try await merge()
    }
}
