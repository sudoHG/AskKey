import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The freeze with its reason: what starts it, what ends it, and what each stop in between leaves. The choice at a fork
/// is in `SyncFreezeTests+Choice.swift`, the damaged and hostile rows in `SyncFreezeTests+Rows.swift`.
final class SyncFreezeTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// Heads of `mac` that freeze who reads them, each with its reason.
    static let evidence: [(SyncFreezeReason, (Mac) async throws -> SyncFetchedRecord)] = [
        (.differs, { try await $0.head(at: 1, digest: Mac.digest("other")) }),
        (.ahead, { try await $0.head(at: 9, digest: Mac.digest("other")) }),
        (.unopened, { try await $0.head(epoch: 3) })
    ]

    /// A and B, which has a credential of A's that agents may use.
    func pair() async throws -> (a: Mac, b: Mac) {
        let macs = try await library("A", "B")
        insert(try await macs[0].item(Mac.id("item"), [(macs[0], 1)], "SYNTHETIC-ONE", permission: .allowed))
        try await macs[1].coordinator.refresh()
        XCTAssertEqual(try macs[1].credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
        return (macs[0], macs[1])
    }

    func assertFreeze(_ reason: SyncFreezeReason?, on mac: Mac, _ message: String = "", file: StaticString = #filePath,
                      line: UInt = #line) async throws {
        let isFrozen = await mac.coordinator.isFrozen, status = try await mac.coordinator.status
        XCTAssertEqual(status.freeze, reason, message, file: file, line: line)
        XCTAssertEqual(isFrozen, reason != nil, message, file: file, line: line)
        XCTAssertEqual(try mac.vault.syncBinding()?.freeze, reason, message, file: file, line: line)
    }

    // MARK: Reasons

    /// Every reason stops content, makes an Allow ask, is kept over a relaunch, and ends with a head that fits.
    func testEachReasonIsKeptAndEndsByItself() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            let (a, b) = try await pair()
            insert(try await head(a))
            insert(try await a.item(Mac.id("item"), [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .allowed))
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                try await assertFreeze(reason, on: b)
                let isApplied = await b.coordinator.isApplied
                XCTAssertTrue(isApplied, "kept by rule")
                XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"], "\(reason)")
                XCTAssertEqual(try b.stagedItems.count, 1)
                try await b.relaunch()
                try await assertFreeze(reason, on: b, "before anything is read")
            }
            insert(try await a.head())
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-edit, allowed"], "\(reason)")
            XCTAssertEqual(try b.stagedItems, [])
        }
    }

    /// What a head has beyond this Mac's chain counts only once a complete fetch has not brought it, and never while a
    /// statement stands that only an update reads. A freeze that stands goes on over an incomplete one.
    func testEvidenceBeyondTheChainWaitsForACompleteFetch() async throws {
        for (reason, head) in Self.evidence where reason != .differs {
            try await startOver()
            let (a, b) = try await pair()
            insert(try await head(a))
            b.transport.failNext(.fetch, with: .networkUnavailable, after: 1)
            await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
            var evidence = try await b.pass.evidence.values.count
            XCTAssertEqual(evidence, 1)
            try await assertFreeze(nil, on: b, "\(reason)")
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
            try await b.coordinator.refresh()
            try await assertFreeze(reason, on: b)
            b.transport.failNext(.fetch, with: .networkUnavailable)
            await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
            try await assertFreeze(reason, on: b)

            // Before a head that fits, the next statement comes in a format that only an update reads.
            insert(try await a.head())
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
            var newer = try record(try await a.rotate().recordName)
            newer.formatVersion = 2
            insert(newer)
            insert(try await head(a))
            try await b.coordinator.refresh()
            let pass = try await b.pass
            evidence = pass.evidence.values.count
            XCTAssertTrue(pass.needsNewerVersion)
            XCTAssertEqual(evidence, 1)
            try await assertFreeze(nil, on: b, "the newer statement explains \(reason)")
        }
    }

    /// The server hides this Mac's own Remove. All that shows is a head it cannot open, which is enough to stop agents
    /// from using what the others have taken from it.
    func testAWithheldRemoveFreezesUntilItArrives() async throws {
        let (a, b) = try await pair()
        server.withhold(from: "B") { $0.hasPrefix("s_") }
        try await a.remove(b.admission)
        insert(try await a.head())
        try await b.coordinator.refresh()
        try await assertFreeze(.unopened, on: b)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
        server.release(to: "B")
        try await b.coordinator.refresh()
        let ended = try await b.pass.update.ended
        XCTAssertEqual(ended, .removed)
        XCTAssertEqual(try b.vault.syncBinding()?.state, .removed)
        try await assertFreeze(nil, on: b, "nothing acts on it any more")
        XCTAssertNil(try b.vault.syncBinding()?.freezeCapsRows)
        // No thaw comes any more, so the person's own choice counts from here on.
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
        let id = try XCTUnwrap(b.credentialID(Mac.id("item"))), tag = try XCTUnwrap(b.vault.store.credentialRowTag(id: id))
        try b.vault.updateCredentialPermission(id: id, expectedTag: tag, permission: .allowed, using: .allow)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
        // Nor does Use Allow from other Macs bring the freeze back, in either direction.
        try b.vault.turnOffSyncAllowRemote(libraryID: Mac.libraryID)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
        try b.vault.turnOnSyncAllowRemote(libraryID: Mac.libraryID, using: .allow)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
    }

    /// A withheld Rotate comes after all: the freeze ends, and what was sealed under its epoch applies with it.
    func testAWithheldRotateEndsTheFreezeWhenItArrives() async throws {
        let (a, b) = try await pair()
        server.withhold(from: "B") { $0.hasPrefix("s_") }
        try await a.rotate()
        insert(try await a.head())
        insert(try await a.item(Mac.id("item"), [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .allowed, epoch: 2))
        try await b.coordinator.refresh()
        try await assertFreeze(.unopened, on: b)
        XCTAssertEqual(try b.setAside, [])
        XCTAssertEqual(try stagedHeadEpochs(b), [2])
        server.release(to: "B")
        // The same head opens in the pass that brings the key, so one refresh is enough and A has nothing to send again.
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedHeads, [])
        try await assertFreeze(nil, on: b)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-edit, allowed"])
    }

    /// Only a copy that could be a newer head says that there is an epoch beyond this Mac's, and none of the others takes
    /// that back.
    func testWhatNeitherSetsNorClearsAnUnopenedHead() async throws {
        let (a, b) = try await pair(), first = try await a.head()
        insert(first)
        insert(try await a.head())
        try await b.coordinator.refresh()
        var bare = try await a.head(epoch: 3), newer = bare
        bare.body = nil
        newer.formatVersion = 2
        let impossible: [SyncFetchedRecord] = [0, -1, Int64(UInt32.max) + 1, .max].map {
            var record = newer
            (record.epoch, record.formatVersion) = ($0, 1)
            return record
        }
        for reason in [nil, SyncFreezeReason.unopened] {
            if reason != nil { insert(try await a.head(epoch: 3)) }
            try await b.coordinator.refresh()
            for (index, copy) in ([first, bare, newer] + impossible).enumerated() {
                insert(copy)
                try await b.coordinator.refresh()
                try await assertFreeze(reason, on: b, "copy \(index)")
                XCTAssertEqual(try stagedHeadEpochs(b).contains(3), reason != nil, "copy \(index)")
            }
        }
        insert(try await a.head())
        try await b.coordinator.refresh()
        try await assertFreeze(nil, on: b)
        XCTAssertEqual(try b.stagedHeads, [])
    }

    /// The newest copy says which epoch, and the row of the one before goes, or it would say its own again once the other
    /// has opened.
    func testTheEpochOfTheNewestCopyCounts() async throws {
        let (a, b) = try await pair()
        server.withhold(from: "B") { $0.hasPrefix("s_") }
        insert(try await a.head(epoch: 4))
        try await b.coordinator.refresh()
        try await assertFreeze(.unopened, on: b)
        try await a.rotate()
        insert(try await a.head())
        try await b.coordinator.refresh()
        try await assertFreeze(.unopened, on: b)
        XCTAssertEqual(try stagedHeadEpochs(b), [2])
        server.release(to: "B")
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
        }
    }

    /// A copy under a later epoch and a newer one that opens come with one fetch. Wherever the pass is stopped, the first says
    /// nothing any more in the next one, which reads both again.
    func testAStopBetweenTwoCopiesOfAHead() async throws {
        try await stopEverywhere({
            let (a, b) = try await self.pair()
            try self.stage([try await a.head(epoch: 3), try await a.head()], on: b)
            return b
        }, again: {
            try await $0.coordinator.refresh()
            try await $0.coordinator.refresh()
        }, atLeast: 3) { b, message in XCTAssertNil(try b.vault.syncBinding()?.freeze, message) }
    }

    /// A member that is gone never freezes anybody, so removing the one whose head says more ends the freeze, and a Remove
    /// can be appended while it lasts.
    func testRemovingTheMemberThatSaysMoreEndsTheFreeze() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try c.admission
            insert(try await head(c))
            try await b.coordinator.refresh()
            try await assertFreeze(reason, on: b)
            try await b.remove(admission)
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
            // Neither what is kept of its head nor another one says anything any more.
            insert(try await head(c))
            for mac in [a, b] {
                try await mac.coordinator.refresh()
                try await mac.coordinator.refresh()
                try await assertFreeze(nil, on: mac)
            }
        }
    }

    /// The stored head that froze this Mac is damaged. That takes nothing back: only the member's next head does.
    func testADamagedHeadEndsNoFreeze() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            let (a, b) = try await pair()
            insert(try await head(a))
            try await b.coordinator.refresh()
            // An unopened one is still staged, and would say so again.
            try b.write(#"DELETE FROM "sync_inbound""#)
            try b.damageHead(a.admission)
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                let evidence = try await b.pass.evidence
                XCTAssertEqual(evidence, [:])
                try await assertFreeze(reason, on: b)
                try await b.relaunch()
            }
            insert(try await a.head())
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
        }
    }

    /// It starts none either.
    func testADamagedHeadStartsNoFreeze() async throws {
        let (a, b) = try await pair()
        insert(try await a.head())
        try await b.coordinator.refresh()
        try b.damageHead(a.admission)
        try await b.coordinator.refresh()
        try await assertFreeze(nil, on: b)
    }

    // MARK: Credentials

    /// A credential created here while the Mac is frozen takes the freeze though no other row is bound yet, and what the
    /// person chose counts at the thaw. With Use Allow from other Macs off, nothing is capped.
    func testACredentialCreatedWhileFrozenAsks() async throws {
        for usesRemote in [true, false] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            if !usesRemote { try b.vault.turnOffSyncAllowRemote(libraryID: Mac.libraryID) }
            insert(try await a.head(at: 1, digest: Mac.digest("other")))
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials, [])
            _ = try b.vault.createTextCredential(.init(name: "SYNTHETIC-NEW", value: "synthetic", permission: .allowed), using: .allow)
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic, " + (usesRemote ? "ask" : "allowed")])
            insert(try await a.head())
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic, allowed"])
        }
    }

    /// Use Allow from other Macs changes while the Mac is frozen: the freeze is what the binding says, and the next
    /// credential follows.
    func testTheSettingChangesWhileFrozen() async throws {
        let (a, b) = try await pair()
        insert(try await a.head(at: 1, digest: Mac.digest("other")))
        try await b.coordinator.refresh()
        try b.vault.turnOffSyncAllowRemote(libraryID: Mac.libraryID)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"], "the Mac keeps what it had")
        try b.vault.turnOnSyncAllowRemote(libraryID: Mac.libraryID, using: .allow)
        _ = try b.vault.createTextCredential(.init(name: "SYNTHETIC-NEW", value: "synthetic", permission: .allowed), using: .allow)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic, ask", "SYNTHETIC-ONE = synthetic-value, ask"])
        try await b.coordinator.refresh()
        try await assertFreeze(.differs, on: b)
        insert(try await a.head())
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic, allowed", "SYNTHETIC-ONE = synthetic-value, allowed"])
    }

    // MARK: While frozen

    /// Restrictions and Removes apply, a restriction goes out, and no content does.
    func testWhatStillWorksWhileFrozen() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        for name in ["one", "two"] { insert(try await a.item(Mac.id(name), [(a, 1)], "SYNTHETIC-\(name)")) }
        insert(try await c.item(Mac.id("three"), [(c, 1)], "SYNTHETIC-three"))
        try await b.coordinator.refresh()
        insert(try await a.head(at: 9, digest: Mac.digest("other")))
        insert(try await a.item(Mac.id("one"), [(a, 2)], "SYNTHETIC-one", "synthetic-edit", permission: .hidden))
        try b.edit(Mac.id("two"), "SYNTHETIC-two", "synthetic-local")
        try await b.coordinator.refresh()
        try await assertFreeze(.ahead, on: b)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-one = synthetic-value, hidden", "SYNTHETIC-three = synthetic-value, ask",
                                           "SYNTHETIC-two = synthetic-local, ask"])
        try await b.remove(c.admission)
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [Mac.id("three")])
        try await b.rotate()
        let pass = try await b.pass
        XCTAssertEqual(pass.chain.tip.kind, .rotate)
        XCTAssertTrue(pass.allowsBuilding, "the build itself says what may go out")
        let two = try XCTUnwrap(b.credentialID(Mac.id("two"))), tag = try XCTUnwrap(b.vault.store.credentialRowTag(id: two))
        try b.vault.updateCredentialPermission(id: two, expectedTag: tag, permission: .hidden, using: .allow)
        let counters = await b.coordinator.counters
        let context = SyncBuildContext(
            permit: SyncPermit(try b.vault.deviceAccess.permit(), libraryID: Mac.libraryID, userRecordName: Mac.account),
            libraryID: Mac.libraryID, writerAdmission: try b.admission, epoch: pass.chain.state.newestEpoch, identity: b.identity,
            frozen: await b.coordinator.isFrozen, nextCounter: counters.next)
        let built = try b.vault.buildSyncVersions(context)
        XCTAssertEqual(built.map(\.restrictionOnly), [true])
        XCTAssertEqual(try built.map { try $0.version().itemID }, [Mac.id("two")])
    }

    // MARK: Stops

    /// What a stop is judged by, and where the pass ends: the state, the freeze and what each credential allows.
    private func outcome(_ mac: Mac) async throws -> [String] {
        let state = try await mac.state
        return state + ["freeze \(String(describing: try mac.vault.syncBinding()?.freeze))"]
    }

    /// Runs `step` on what `scenario` leaves, stopped after each of its commits in turn, as a crash would stop it. A new
    /// coordinator on the same library then ends where an undisturbed one does.
    func stopEverywhere(_ scenario: () async throws -> Mac, _ step: (Mac) async throws -> Void = { try await $0.coordinator.refresh() },
                        again: (Mac) async throws -> Void = { try await $0.coordinator.refresh() }, atLeast commits: Int,
                        stopped: (Mac, String) async throws -> Void) async throws {
        let undisturbed = try await scenario(), counting = SyncCommitObserver()
        try undisturbed.observe(counting)
        try await step(undisturbed)
        try undisturbed.stopObserving(counting)
        let state = try await outcome(undisturbed)
        XCTAssertGreaterThanOrEqual(counting.count, commits)
        for allowed in 0..<counting.count {
            try await startOver()
            let mac = try await scenario(), stop = SyncCommitObserver(allowing: allowed)
            try mac.observe(stop)
            try? await step(mac)
            XCTAssertEqual(stop.count, allowed)
            try mac.stopObserving(stop)
            try await stopped(mac, "stopped after \(allowed) commits")
            try await mac.relaunch()
            try await again(mac)
            let ended = try await outcome(mac)
            XCTAssertEqual(ended, state, "stopped after \(allowed) commits")
        }
    }

    /// Nothing of the pass that brings a reason applies before the freeze, and the freeze is on every credential at once.
    func testAStopInAFreeze() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            try await stopEverywhere({
                let (a, b) = try await self.pair()
                self.insert(try await a.item(Mac.id("two"), [(a, 1)], "SYNTHETIC-TWO", permission: .allowed))
                try await b.coordinator.refresh()
                self.insert(try await head(a))
                self.insert(try await a.item(Mac.id("item"), [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .hidden))
                self.insert(try await a.item(Mac.id("new"), [(a, 1)], "SYNTHETIC-NEW", permission: .allowed))
                return b
            }, atLeast: 6) { b, message in
                let isFrozen = try b.vault.syncBinding()?.freeze != nil, credentials = try b.credentials
                XCTAssertEqual(credentials.contains("SYNTHETIC-TWO = synthetic-value, ask"), isFrozen, "\(reason), " + message)
                XCTAssertEqual(credentials.count, 2, message)
                XCTAssertFalse(credentials.contains { $0.contains("synthetic-edit") }, message)
                XCTAssertTrue(isFrozen || !credentials.contains { $0.hasSuffix("hidden") }, message)
            }
        }
    }

    /// Until everything that the freeze held back has applied, no Allow is back, not even on a credential that came with
    /// the same pass, and nothing is built.
    func testAStopInAThaw() async throws {
        for (reason, head) in Self.evidence {
            try await startOver()
            try await stopEverywhere({
                let (a, b) = try await self.pair()
                self.insert(try await a.item(Mac.id("two"), [(a, 1)], "SYNTHETIC-TWO"))
                try await b.coordinator.refresh()
                self.insert(try await head(a))
                self.insert(try await a.item(Mac.id("item"), [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .allowed))
                self.insert(try await a.item(Mac.id("new"), [(a, 1)], "SYNTHETIC-NEW", permission: .allowed))
                self.insert(try await a.item(Mac.id("two"), [(a, 2)], "SYNTHETIC-TWO", "synthetic-remote"))
                try b.edit(Mac.id("two"), "SYNTHETIC-TWO", "synthetic-local")
                try await b.coordinator.refresh()
                XCTAssertEqual(try b.vault.syncBinding()?.freeze, reason)
                self.insert(try await a.head())
                return b
            }, atLeast: 9) { b, message in
                let isFrozen = try b.vault.syncBinding()?.freeze != nil, credentials = try b.credentials
                XCTAssertEqual(credentials.contains { $0.hasSuffix("allowed") }, !isFrozen, "\(reason), " + message)
                XCTAssertTrue(try !isFrozen || b.vault.syncBuiltVersions().isEmpty, message)
                if !isFrozen { XCTAssertEqual(credentials.count { $0.hasSuffix("allowed") }, 2, message) }
            }
        }
    }
}
