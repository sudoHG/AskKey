import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// When a fetch counts as applied, and what a pass does around its items: departures before them, offers from this Mac's
/// own rows and branches after them, and only restrictions while the Mac is frozen.
extension SyncPipelineTests {
    private func applied(_ mac: Mac) async -> Bool { await mac.coordinator.isApplied }

    /// Another record under the head ID of `mac`, which says that the chain has another statement at position 1.
    private func differing(_ mac: Mac) async throws -> SyncFetchedRecord { try await mac.head(at: 1, digest: Mac.digest("other")) }

    /// Only a complete fetch whose rows are all processed counts, and only until the next one begins.
    func testAnAppliedFetchEndsWithTheNextOne() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        try await b.relaunch()
        var isApplied = await applied(b)
        XCTAssertFalse(isApplied, "nothing fetched yet")
        try await b.coordinator.refresh()
        isApplied = await applied(b)
        XCTAssertTrue(isApplied)

        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        let hold = b.transport.holdNext(.fetch)
        let refresh = Task { try await b.coordinator.refresh() }
        await hold.reached()
        isApplied = await applied(b)
        XCTAssertFalse(isApplied, "a later fetch with rows not yet processed")
        await hold.release()
        try await refresh.value
        isApplied = await applied(b)
        XCTAssertTrue(isApplied)

        b.transport.failNext(.fetch, with: .other)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        isApplied = await applied(b)
        XCTAssertFalse(isApplied, "a failed fetch")
        try await b.coordinator.refresh()
        b.vault.deviceAccess.invalidateAccount()
        isApplied = await applied(b)
        XCTAssertFalse(isApplied, "the gate closed")
    }

    /// A fetch that breaks off applies what it brought, all the same, and builds nothing.
    func testAnIncompleteFetchAppliesWhatItBrought() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        for name in ["first", "second"] { insert(try await a.item(Mac.id(name), [(a, 1)], "SYNTHETIC-\(name)")) }
        b.transport.pageSize = 1
        b.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        XCTAssertEqual(try b.credentials.count, 1)
        XCTAssertEqual(try b.stagedItems, [])
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials.count, 2)
    }

    /// Before its Mac is a member, a joining library stages items and applies none; the first refresh as one does.
    func testAMacThatIsNoMemberYetAppliesNothing() async throws {
        let macs = try await library("A"), a = macs[0], b = try mac("B")
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        try await a.add(b)
        try b.begin()
        let joined = try await b.coordinator.join(transcript: Mac.transcript("B"), addedBy: a.card)
        XCTAssertEqual(joined, .joined)
        try await b.coordinator.refresh()
        var isApplied = await applied(b)
        XCTAssertFalse(isApplied)
        XCTAssertEqual(try b.credentials, [])
        XCTAssertEqual(try b.stagedItems.count, 1)
        try b.becomeMember()
        try await b.coordinator.refresh()
        isApplied = await applied(b)
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.credentials.count, 1)
    }

    /// A fetch that brings this Mac's own Remove applies nothing any more, and does not repeat the last one's failure.
    func testARemovedMacAppliesNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        insert(try await a.item(Mac.id("before"), [(a, 1)], "SYNTHETIC-BEFORE"))
        try b.write("""
            CREATE TRIGGER "synthetic" BEFORE DELETE ON "sync_inbound" WHEN OLD."record_name" LIKE 'i%'
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
        do {
            try await b.coordinator.refresh()
            XCTFail("the rows cannot go")
        } catch {}
        try b.write(#"DROP TRIGGER "synthetic""#)
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        try await a.remove(b.admission)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncBinding()?.state, .removed)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-BEFORE = synthetic-value, ask"])
        let isApplied = await applied(b)
        XCTAssertFalse(isApplied)
    }

    // MARK: Departures

    /// A Remove of this Mac's own withdraws at once what it ends, before any fetch: once its answer comes, once it is
    /// found on the server after an answer that never came, and once it is found there though the fetch left it out.
    func testAnOwnRemoveWithdrawsAtOnce() async throws {
        for (loses, isLeftOut) in [(false, false), (true, false), (true, true)] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], id = Mac.id("item")
            insert(try await b.item(id, [(b, 1)], "SYNTHETIC-ONE"))
            try await a.coordinator.refresh()
            XCTAssertEqual(try a.vault.syncCredentialsToChange().count, 0)
            if loses {
                // The App stops before it has heard of it, so the order still runs.
                try a.vault.orderSyncRemoval(.init(target: b.admission, exposure: .replacedOrReset),
                                             binding: XCTUnwrap(a.vault.syncBinding()?.id))
                a.transport.failNext(.send, with: .timedOut, after: 1)
                await assertThrows(SyncTransportError.timedOut) { try await a.remove(b.admission) }
                XCTAssertEqual(try a.vault.syncHolds(), [])
                let name = try SyncStatement(bytes: try XCTUnwrap(a.stored)).recordName.text
                try await a.relaunch()
                if isLeftOut { try await c.rotate() }
                let hold = a.transport.holdNext(.fetchRecords)
                let finishing = Task { try await a.coordinator.finishAppend() }
                await hold.reached()
                if isLeftOut { server.withhold(from: "A") { $0 == name } }
                await hold.release()
                let finished = try await finishing.value
                XCTAssertNotNil(finished)
            } else {
                try await a.remove(b.admission)
            }
            XCTAssertEqual(try a.vault.syncHolds().map(\.itemID), [id], "loses the answer: \(loses), left out: \(isLeftOut)")
            XCTAssertEqual(try a.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name), ["SYNTHETIC-ONE"])
        }
    }

    /// The App stops after the Remove is staged and before the chain step takes it in. The next start finishes its stored
    /// append without a fetch, and withdraws then.
    func testARemoveStagedBeforeARelaunchWithdrawsWithoutAFetch() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], id = Mac.id("item")
        insert(try await b.item(id, [(b, 1)], "SYNTHETIC-ONE"))
        try await a.coordinator.refresh()
        a.transport.failNext(.send, with: .timedOut, after: 1)
        await assertThrows(SyncTransportError.timedOut) { try await a.remove(b.admission) }
        let removal = try SyncStatement(bytes: try XCTUnwrap(a.stored))
        try stage([try record(removal.recordName)], on: a)
        try await a.relaunch()
        a.transport.failNext(.fetch, with: .other)
        a.transport.failNext(.fetchRecords, with: .other)
        let finished = try await a.coordinator.finishAppend()
        XCTAssertEqual(finished, removal)
        XCTAssertEqual(try a.vault.syncHolds().map(\.itemID), [id])
        XCTAssertEqual(try a.credentials, ["SYNTHETIC-ONE = synthetic-value, hidden"])
        XCTAssertEqual(try a.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name), ["SYNTHETIC-ONE"])
        XCTAssertEqual(try a.vault.syncBinding()?.departuresSettled, removal.digest.rawValue)
    }

    /// The items' storage fails, which a refresh says; a Remove of a lost Mac goes out all the same.
    func testItemsThatFailStopNoAppend() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        try b.write("""
            CREATE TRIGGER "synthetic" BEFORE DELETE ON "sync_inbound" WHEN OLD."record_name" LIKE 'i%'
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
        do {
            try await b.coordinator.refresh()
            XCTFail("the rows cannot go")
        } catch {}
        let isComplete = await b.coordinator.isComplete, isApplied = await applied(b)
        XCTAssertTrue(isComplete)
        XCTAssertFalse(isApplied)
        let removal = try await b.remove(c.admission)
        try await a.coordinator.refresh()
        let tip = try await a.pass.chain.tip
        XCTAssertEqual(tip, removal)
    }

    /// A version that a departed Mac could read joins the Credentials to Change whenever it comes, and every pass derives
    /// the list again from what this Mac holds.
    func testExposuresAreRecordedInEveryPass() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        try await a.remove(c.admission)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncCredentialsToChange().flatMap(\.entries), [])
        // Written before the Remove, and withheld until now.
        insert(try await a.item(Mac.id("late"), [(a, 1)], "SYNTHETIC-LATE"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name), ["SYNTHETIC-LATE"])
        try b.write(#"DELETE FROM "sync_exposures""#)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name), ["SYNTHETIC-LATE"])
        let binding = try XCTUnwrap(b.vault.syncBinding()), tip = try await b.pass.chain.state.digest
        XCTAssertEqual(binding.departuresSettled, tip.rawValue)
    }

    // MARK: Frozen

    /// While a member's head has another statement at a position this Mac knows, an arrival applies only its restrictions
    /// and stays staged; once its head fits again, the rest applies.
    func testAFrozenMacAppliesOnlyRestrictions() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item"), name = SyncRecordName.item(id).text
        insert(try await a.item(id, [(a, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        insert(try await differing(a))
        insert(try await a.item(id, [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .hidden))
        insert(try await a.item(Mac.id("new"), [(a, 1)], "SYNTHETIC-NEW"))
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            let isFrozen = await b.coordinator.isFrozen, isApplied = await applied(b)
            XCTAssertTrue(isFrozen)
            XCTAssertTrue(isApplied, "kept by rule")
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, hidden"])
            XCTAssertEqual(Set(try b.stagedItems), [name, SyncRecordName.item(Mac.id("new")).text])
        }
        insert(try await a.head())
        try await b.coordinator.refresh()
        let isFrozen = await b.coordinator.isFrozen
        XCTAssertFalse(isFrozen)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic-value, ask", "SYNTHETIC-ONE = synthetic-edit, hidden"])
        XCTAssertEqual(try b.stagedItems, [])
    }

    /// An open fork freezes too, also on the Mac that keeps its own branch.
    func testAnOpenForkFreezes() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        server.ignoresChangeTags = true
        let hold = a.transport.holdNext(.send, at: .request)
        async let first = a.rotate()
        await hold.reached()
        _ = try await b.rotate()
        await hold.release()
        _ = try await first
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        for mac in [b, c] {
            try await mac.coordinator.refresh()
            let isFrozen = await mac.coordinator.isFrozen
            XCTAssertTrue(isFrozen)
            XCTAssertEqual(try mac.credentials, [])
            XCTAssertEqual(try mac.stagedItems.count, 1)
        }
    }

    /// A conflict found just before a fork opened gets no branch while it is open.
    func testAnOpenForkBuildsNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item")
        insert(try await a.item(id, [(a, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        try b.edit(id, "SYNTHETIC-ONE", "synthetic-local")
        server.ignoresChangeTags = true
        let hold = a.transport.holdNext(.send, at: .request)
        async let first = a.rotate()
        await hold.reached()
        _ = try await b.rotate()
        insert(try await a.item(id, [(a, 2)], "SYNTHETIC-ONE", "synthetic-remote"))
        b.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [id])
        await hold.release()
        _ = try await first
        try await b.coordinator.refresh()
        let pass = try await b.pass, isApplied = await applied(b)
        XCTAssertTrue(pass.chain.hasOpenFork)
        XCTAssertTrue(pass.allowsBuilding, "only the freeze stands in the way")
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.vault.syncBuiltVersions(), [])
    }

    /// What a freeze held back from this Mac's own rows is offered after it: the version that covers a withdrawn one, onto
    /// which this Mac's Hide moves.
    func testACoveringVersionAppliesOnceTheFreezeEnds() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], id = Mac.id("item")
        insert(try await c.item(id, [(a, 4), (c, 2)], "SYNTHETIC-ONE", "synthetic-c"))
        try await b.coordinator.refresh()
        let credential = try XCTUnwrap(b.credentialID(id)), tag = try XCTUnwrap(b.vault.store.credentialRowTag(id: credential))
        try b.vault.updateCredentialPermission(id: credential, expectedTag: tag, permission: .hidden, using: .accepted)
        insert(try await a.item(id, [(a, 5), (c, 2)], "SYNTHETIC-ONE", "synthetic-covering"))
        // Incomplete, so that it builds no branch yet.
        b.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [id])
        insert(try await differing(a))
        try await a.remove(c.admission)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-c, hidden"])
        XCTAssertEqual(try b.vault.syncBuiltVersions(), [], "frozen")
        insert(try await a.head())
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-covering, hidden"])
        XCTAssertEqual(try b.vault.syncConflicts(), [])
    }

    /// A head under an epoch this Mac lacks is evidence after its staged row is gone and after a relaunch, also once the
    /// chain has the epoch, until the member's next head opens.
    func testAnUnopenedHeadOutlivesItsRow() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], admission = try a.admission
        insert(try await a.head(epoch: 2))
        try await b.coordinator.refresh()
        try b.write(#"DELETE FROM "sync_inbound" WHERE "record_name" LIKE 'h%'"#)
        try await b.relaunch()
        try await b.coordinator.refresh()
        var evidence = try await b.pass.evidence
        XCTAssertEqual(evidence, [admission: .unopened])
        try await a.rotate()
        try await b.coordinator.refresh()
        evidence = try await b.pass.evidence
        XCTAssertEqual(evidence, [admission: .unopened])
        insert(try await a.head())
        try await b.coordinator.refresh()
        evidence = try await b.pass.evidence
        XCTAssertEqual(evidence, [:])
    }

    // MARK: After the items

    /// Versions held as newer are offered again in a pass, once this version reads them.
    func testAnUnderstoodNewerFormatIsOfferedAgain() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item")
        let version = try a.version(id, [(a, 1)], content: Mac.content("SYNTHETIC-ONE"))
        try b.vault.store.writeSyncTables {
            try $0.hold(SyncInboundItem(version: version, wrapEpoch: 1, systemFields: Data()), reason: .newerFormat)
        }
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
    }

    /// A staged Hidden branch whose original is not here yet, only held: as the loser of a name that becomes free in this
    /// very fetch, or in a format this version has come to read. The original applies after the staged rows, and the
    /// branch's restriction with it. What follows the branch's row without deciding it, a deletion or a copy that may
    /// still open, changes nothing about that.
    func testAnOriginalOfferedAgainMeetsItsStagedBranchInTheSamePass() async throws {
        enum Later: CaseIterable { case nothing, deletion, undecided }
        let origin = Mac.id("origin"), branch = Mac.id("branch"), holder = Mac.id("a holder")
        let name = SyncRecordName.item(branch).text
        for isCollision in [true, false] {
            for later in Later.allCases {
                try await startOver()
                let message = "collision: \(isCollision), then \(later)"
                let macs = try await library("A", "B"), a = macs[0], b = macs[1]
                if isCollision {
                    insert(try await a.item(holder, [(a, 1)], "SYNTHETIC-ORIGIN"))
                    insert(try await a.item(origin, [(a, 2)], "SYNTHETIC-ORIGIN", permission: .allowed))
                    try await b.coordinator.refresh()
                    XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [origin], message)
                    insert(try await a.item(holder, [(a, 3)], "SYNTHETIC-RENAMED"))
                } else {
                    let version = try a.version(origin, [(a, 2)], content: Mac.content("SYNTHETIC-ORIGIN", permission: .allowed))
                    try b.vault.store.writeSyncTables {
                        try $0.hold(SyncInboundItem(version: version, wrapEpoch: 1, systemFields: Data()), reason: .newerFormat)
                    }
                }
                let hidden = try await a.sealed(try a.version(branch, [(a, 4)], kind: .branch, origin: origin, content: Mac.content(
                    "SYNTHETIC-ORIGIN", "synthetic-branch", permission: .hidden)))
                try stage([hidden], on: b)
                var beyond = hidden
                beyond.epoch = 9
                switch later {
                case .nothing: break
                case .deletion: try stage([], deletions: [name], on: b)
                case .undecided: try stage([beyond], on: b)
                }
                try await b.coordinator.refresh()
                let origins: [String] = ["SYNTHETIC-ORIGIN = synthetic-value, hidden"]
                let renamed: [String] = isCollision ? ["SYNTHETIC-RENAMED = synthetic-value, ask"] : []
                XCTAssertEqual(try b.credentials, origins + renamed, message)
                XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [origin], message)
                XCTAssertEqual(try b.stagedItems, later == .undecided ? [name] : [], message)
                XCTAssertEqual(try b.vault.syncServerRecord(itemID: branch) == nil, later == .deletion, message)
            }
        }
    }

    /// This Mac's unsent side of a conflict becomes a branch in the pass that finds the conflict, but only over an applied
    /// fetch, not frozen, under an epoch it may write in. Its counter is above every one it has seen.
    func testABranchIsBuiltOnlyWhenThisMacMayWrite() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], id = Mac.id("item")
        insert(try await a.item(id, [(a, 1), (b, 40)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        try b.edit(id, "SYNTHETIC-ONE", "synthetic-local")
        insert(try await a.item(id, [(a, 2), (b, 40)], "SYNTHETIC-ONE", "synthetic-remote"))
        func assertNothingBuilt(_ message: String, line: UInt = #line) throws {
            XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [id], message, line: line)
            XCTAssertEqual(try b.vault.syncBuiltVersions(), [], message, line: line)
        }
        b.transport.failNext(.fetch, with: .other, after: 1)
        await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
        try assertNothingBuilt("an incomplete fetch")

        insert(try await differing(a))
        try await b.coordinator.refresh()
        try assertNothingBuilt("frozen")
        insert(try await a.head(at: 9, digest: Mac.digest("other")))
        try await b.coordinator.refresh()
        try assertNothingBuilt("the chain goes on beyond what this Mac has")
        insert(try await a.head())
        // Its final head never arrives, so the Leave stays pending.
        try await c.leave(naming: c.signedHead())
        try await b.coordinator.refresh()
        try assertNothingBuilt("a pending Leave")

        // A record that fails keeps the fetch from being applied.
        try await a.rotate()
        let bad = Mac.id("bad")
        try b.fail(bad)
        insert(try await a.item(bad, [(a, 1)], "SYNTHETIC-BAD"))
        try await b.coordinator.refresh()
        try assertNothingBuilt("a failed record")
        try b.repair(bad)
        try await b.coordinator.refresh()
        let built = try b.vault.syncBuiltVersions()
        XCTAssertEqual(built.count, 1)
        let branch = try XCTUnwrap(built.first).version()
        XCTAssertEqual(branch.kind, .branch)
        XCTAssertEqual(branch.originID, id)
        XCTAssertEqual(branch.firstEpoch, 2)
        XCTAssertEqual(branch.vector.counter(for: b.identity.deviceID), 41)
        let failure = try await b.coordinator.items.get().buildFailure
        XCTAssertNil(failure)
    }

    /// The pass builds branches and nothing else: what has met no conflict waits for the send.
    func testAnEditWithoutAConflictIsNotBuiltByThePass() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item")
        insert(try await a.item(id, [(a, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        try b.edit(id, "SYNTHETIC-ONE", "synthetic-local")
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncPendingIntents().count, 1)
        XCTAssertEqual(try b.vault.syncBuiltVersions(), [])
    }
}
