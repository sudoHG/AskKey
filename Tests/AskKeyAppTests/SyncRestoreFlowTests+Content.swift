import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the preview counts, and when it gives no answer.
extension SyncRestoreFlowTests {
    private func delete(_ name: SyncRecordName) { server.deleteRecord(named: name.text, in: Mac.libraryID) }

    /// The record with a body that no key opens.
    private func damaged(_ record: SyncFetchedRecord) -> SyncFetchedRecord {
        var record = record
        record.body = Data(count: 100)
        return record
    }

    private func newer(_ record: SyncFetchedRecord) -> SyncFetchedRecord {
        var record = record
        record.formatVersion = 2
        return record
    }

    // MARK: What is missing

    /// Each item is counted once, however much is wrong with it. An older version than a head lists still comes back.
    func testEachMissingItemCountsOnce() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1]
        let items = try ["SYNTHETIC-ONE", "SYNTHETIC-TWO", "SYNTHETIC-THREE"].map { try a.create($0) }
        try await a.sync()
        let old = try record(.item(items[0]))
        try a.change("SYNTHETIC-ONE", to: "synthetic-later")
        for mac in [a, b] { try await mac.sync() }
        try await assertLacks(0, credentials: 3, conflicts: 0)
        insert(old)
        try await assertLacks(1, credentials: 3, "a later version was there")
        delete(.item(items[1]))
        try await assertLacks(2, credentials: 2, "and one item is gone")
        insert(damaged(try record(.item(items[2]))))
        try await assertLacks(3, credentials: 1, "and one does not open")
        r.transport.unreadableRecords = [SyncRecordName.item(items[2]).text: .other, SyncRecordName.item(items[0]).text: .other]
        try await assertLacks(3, credentials: 0, "and CloudKit has none of them")
        // No head lists it.
        insert(damaged(SyncFetchedRecord(type: .item, name: SyncRecordName.item(Mac.id("stray")).text, formatVersion: 1, epoch: 1,
                                         body: nil, systemFields: Data())))
        try await assertLacks(4, credentials: 0)
    }

    /// What a removed Mac wrote and the Remove does not list is held on every member, and nobody is left to decide it.
    func testWhatIsHeldIsMissing() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1]
        try a.create("SYNTHETIC-A")
        try b.create("SYNTHETIC-B")
        for mac in macs { try await mac.sync() }
        try await assertLacks(0, credentials: 2)
        try await a.remove(b.admission)
        try await assertLacks(1, credentials: 1)
    }

    /// Until a Rotate lists its Leave, only a leaver's final head says which of its versions count.
    func testWhatALeaverWroteWaitsForItsFinalHead() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1]
        let listed = try b.version(Mac.id("listed"), [(b, 1)], content: Mac.content("SYNTHETIC-LISTED"))
        let other = try b.version(Mac.id("other"), [(b, 2)], content: Mac.content("SYNTHETIC-OTHER"))
        let final = try await b.signedHead(30, listing: [listed.listing]), sealed = try await b.sealed(final)
        let twin = try await b.head(30, listing: [listed.listing, other.listing])
        try await b.leave(naming: final)
        for version in [listed, other] { insert(try await b.sealed(version)) }
        let useless: [(SyncFetchedRecord?, String)] = [(nil, "not there"), (damaged(sealed), "damaged"),
                                                       (twin, "not the one that the Leave names")]
        for (record, message) in useless {
            if let record { insert(record) } else { delete(.head(b.member.headID)) }
            try await assertLacks(3, credentials: 0, message)
        }
        insert(newer(sealed))
        try await assertLacks(2, needsUpdate: 1, credentials: 0)
        insert(sealed)
        try await assertLacks(1, credentials: 1)

        // The Rotate that lists the Leave speaks for the head.
        try await a.sync()
        for isThere in [true, false] {
            if !isThere { delete(.head(b.member.headID)) }
            try await assertLacks(1, credentials: 1, "rotated, final head: \(isThere)")
        }
    }

    /// Nobody is left to append the Rotate.
    func testTheLastMembersChange() async throws {
        let a = try await restorable("A")[0]
        let version = try a.version(Mac.id("item"), [(a, 1)], content: Mac.content("SYNTHETIC-ONE"))
        a.clock.advance(by: 500)
        let final = try await a.signedHead(30, listing: [version.listing])
        insert(try await a.sealed(version))
        insert(try await a.sealed(final))
        try await a.leave(naming: final)
        a.clock.advance(by: 500)
        let preview = try await preview()
        XCTAssertEqual(preview.members, [])
        XCTAssertEqual(preview.lastActivity, final.writtenAt)
        XCTAssertEqual([preview.credentials, preview.missing], [1, 0])
        delete(.head(final.headID))
        try await assertLacks(2, credentials: 0)
    }

    /// A member that has not merged yet has no head, so only one that is there and does not open is missing. The heads that
    /// are there say what they list.
    func testAMembersHead() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], version = try b.version(
            Mac.id("item"), [(b, 1)], content: Mac.content("SYNTHETIC-ONE"))
        let head = try await b.head(30, listing: [version.listing]), foreign = try await a.head(31, as: b)
        insert(head)
        try await assertLacks(1, credentials: 0, "the item")
        for (record, message) in [(damaged(head), "damaged"), (foreign, "signed by another Mac")] {
            insert(record)
            try await assertLacks(1, credentials: 0, message)
        }
        insert(newer(head))
        try await assertLacks(0, needsUpdate: 1)
        delete(.head(b.member.headID))
        delete(.head(a.member.headID))
        let preview = try await preview(), tip = try await a.pass.chain.tip
        XCTAssertEqual(preview.missing, 0)
        XCTAssertEqual(preview.lastActivity, tip.createdAt)
    }

    /// What only an update reads is no loss, and is not counted as one. Nothing here breaks a rule of this version but the
    /// last one, whose mapping no Mac delivers.
    func testWhatNeedsAnUpdateIsCountedApart() async throws {
        let a = try await restorable("A")[0], item = try a.create("SYNTHETIC-ONE")
        try await a.sync()
        insert(try await a.sealed(try a.version(Mac.id("content"), [(a, 50)], content: Data("later".utf8), contentFormat: 2)))
        try await assertLacks(0, needsUpdate: 1, credentials: 1)
        insert(newer(try record(.item(item))))
        try await assertLacks(0, needsUpdate: 2, credentials: 0)
        insert(SyncFetchedRecord(type: .item, name: "later", formatVersion: 2, epoch: 0, body: Data(), systemFields: Data()))
        try await assertLacks(0, needsUpdate: 3, credentials: 0)
        // A forged one, or one that an update of the App left, says as much beside an envelope that opens.
        insert(newer(try forgedEnvelope()))
        try await assertLacks(0, needsUpdate: 3, credentials: 0)

        let credential = BackupSnapshot.Credential(
            name: "SYNTHETIC-DENIED", payloadKind: .text,
            components: [CredentialComponentInput(name: "VALUE", value: .text("synthetic"), delivery: .environmentVariable("PATH"))],
            usageInstructions: "", privateNotes: "", groupName: nil, permission: .ask, expiresAt: nil,
            createdAt: a.clock.now(), updatedAt: a.clock.now(), deletedAt: nil)
        let content = try JSONEncoder().encode(CodedCredential(credential))
        insert(try await a.sealed(try a.version(Mac.id("denied"), [(a, 60)], content: content)))
        try await assertLacks(1, needsUpdate: 3, credentials: 0)
    }

    /// A record that changes while a scan runs arrives twice. The newest copy that verifies counts.
    func testARecordThatArrivedTwice() async throws {
        let a = try await restorable("A")[0], name = SyncRecordName.item(try a.create("SYNTHETIC-ONE")), headName = SyncRecordName.head(a.member.headID)
        try await a.sync()
        let old = try record(name), oldHead = try record(headName), oldOnly = try await preview()
        a.clock.advance(by: 60)
        try a.change("SYNTHETIC-ONE", to: "synthetic-later")
        try await a.sync()
        let new = try record(name), newHead = try record(headName), newOnly = try await preview()
        XCTAssertNotEqual(newOnly.digests.remote, oldOnly.digests.remote)
        XCTAssertGreaterThan(newOnly.lastActivity, oldOnly.lastActivity)

        firstCopies = [old, oldHead]
        let both = try await preview()
        XCTAssertEqual(both, newOnly)
        insert(damaged(new))
        let olderItem = try await preview()
        XCTAssertEqual(olderItem.digests.remote, oldOnly.digests.remote)
        XCTAssertEqual([olderItem.credentials, olderItem.missing], [1, 1], "the head lists the one that does not open")
        insert(new)
        // The one with the higher counter, whichever came last.
        firstCopies = [newHead]
        for last in [oldHead, damaged(newHead)] {
            insert(last)
            let preview = try await preview()
            XCTAssertEqual(preview, newOnly)
        }
    }

    // MARK: Conflicts

    /// An open one restores both sides, a deletion adds nothing, and one that was decided is over, also when only one of the
    /// two records says so.
    func testConflicts() async throws {
        for deletion in ["none", "A", "B"] {
            try await startOver()
            let macs = try await restorable("A", "B"), a = macs[0], id = try a.create("SYNTHETIC-ONE")
            for _ in 0..<2 { for mac in macs { try await mac.sync() } }
            for mac in macs {
                if mac.name == deletion {
                    try mac.delete("SYNTHETIC-ONE")
                } else {
                    try mac.change("SYNTHETIC-ONE", to: "synthetic-\(mac.name)")
                }
            }
            try await assertConflict(on: id, macs, deletion)
            let count = deletion == "none" ? 2 : 1
            try await assertLacks(0, credentials: count, conflicts: 1, "deleted on \(deletion)")

            let original = try record(.item(id))
            delete(.item(id))
            let left = try await preview()
            XCTAssertEqual([left.missing, left.openConflicts], [1, 1], "the branch without its original, deleted on \(deletion)")
            insert(original)

            let branch = try XCTUnwrap(server.records(in: Mac.libraryID).first { $0.name.hasPrefix("i_") && $0.name != original.name })
            try a.decide(deletion == "none" ? .keepThisMacs : .keepTheEdit)
            for _ in 0..<2 { for mac in macs { try await mac.sync() } }
            try await assertLacks(0, credentials: 1, conflicts: 0, "decided, deleted on \(deletion)")
            guard case .item(let branchID)? = SyncRecordName(text: branch.name) else { return XCTFail(branch.name) }
            let cleanup = try await onServer(branchID, for: a)
            insert(branch)
            try await assertLacks(0, credentials: 1, conflicts: 0, "the cleanup has not arrived, deleted on \(deletion)")
            insert(try await a.head(100, listing: [try XCTUnwrap(cleanup).listing]))
            try await assertLacks(0, credentials: 1, conflicts: 0, "a head lists the cleanup, deleted on \(deletion)")
        }
    }

    // MARK: This Mac

    /// Its entry in the list is an old one, which is no other Mac, by its device ID or by the binding that ended. What it had
    /// not decided ends.
    func testThisMacsEarlierEntry() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1]
        try await restore()
        try await a.add(r)
        var preview = try await preview()
        XCTAssertEqual(Set(preview.members), ["A", "B"])
        XCTAssertEqual(preview.decisionsEnding, 0)

        let id = try a.create("SYNTHETIC-ONE")
        for _ in 0..<2 { for mac in [a, b] { try await mac.sync() } }
        for mac in [a, b] { try mac.change("SYNTHETIC-ONE", to: "synthetic-\(mac.name)") }
        try await assertConflict(on: id, [a, b])
        try await restore(as: b, ownDevice: r.card.deviceID)
        await assertThrows(SyncTransportError.stalePermit) { try await find() }
        try b.vault.writeSyncTables { try $0.endBinding(.reset) }
        preview = try await self.preview()
        XCTAssertEqual(preview.members, ["A"])
        XCTAssertEqual([preview.credentialsHere, preview.decisionsEnding, preview.credentials], [1, 1, 2])
    }

    /// Nothing is read or stored beside a library that this Mac is in, or joins.
    func testABindingThatStandsIsRefused() async throws {
        let chain = try await restorable("A")[0].pass.chain
        let library = SyncLibraryInventory(libraryID: chain.libraryID, tip: chain.tip.digest, eligibility: .init(state: chain.state),
                                           records: [], newerRecords: 0) { _ in throw SyncMergeError.changed }
        try await restore()
        let inventory = SyncRestoreInventory(library: library, tipDate: chain.tip.createdAt, ownDevice: r.card.deviceID, heads: [],
                                             unreadable: [], newer: [], otherMissing: 0, otherNewer: 0)
        XCTAssertEqual(try r.vault.previewSyncRestore(inventory).members, ["A"])
        let answer = try await find()
        _ = try preview(answer)
        r.transport.pageSize = 1
        let hold = r.transport.holdNext(.scanZone, after: 1)
        let running = Task { try await find() }
        await hold.reached()
        XCTAssertEqual(try stagedRows, 1)
        _ = try r.vault.beginSyncBinding(libraryID: Mac.id("another"), userRecordName: Mac.account)
        await hold.release()
        await assertThrows(SyncTransportError.stalePermit) { try await running.value }
        XCTAssertEqual(try stagedRows, 0)
        await assertThrows(SyncTransportError.stalePermit) { try await find() }
        await assertThrows(SyncRestoreError.inLibrary) { try r.vault.previewSyncRestore(inventory) }
        await assertThrows(SyncRestoreError.inLibrary) { try r.vault.clearSyncRestoreStage() }
        await assertThrows(SyncRestoreError.inLibrary) { try r.vault.stageSyncRestore([]) }
        await assertThrows(SyncRestoreError.inLibrary) { try r.vault.syncRestoreRows() }
        try r.vault.writeSyncTables { try $0.endBinding(.notAdded) }
        let again = try await find()
        XCTAssertEqual(try preview(again).members, ["A"])
    }

    /// A gate that closes ends the call, and nothing that it read is stored after that. The flow goes on once it is open for
    /// the same account, and never for another.
    func testAGateThatClosesEndsOnlyTheCall() async throws {
        try await restorable("A")
        try await restore()
        r.transport.pageSize = 1
        for (call, pages) in [(.libraryZones, 0), (.scanZone, 1)] as [(InMemorySyncTransport.Call, Int)] {
            let hold = r.transport.holdNext(call, after: pages), running = Task { try await find() }
            await hold.reached()
            XCTAssertEqual(try stagedRows, pages)
            r.vault.deviceAccess.invalidateAccount()
            // The server would never have answered.
            await hold.cancelled()
            do {
                _ = try await running.value
                XCTFail("it answered")
            } catch { XCTAssertTrue([.stalePermit, .cancelled].contains(error as? SyncTransportError), "\(call): \(error)") }
            XCTAssertEqual(try stagedRows, pages)
            await assertThrows(SyncTransportError.stalePermit) { try await find() }
            r.openGate()
        }
        let again = try await find()
        XCTAssertEqual(try preview(again).members, ["A"])
        r.openGate(account: "synthetic-other")
        let count = scans.count
        await assertThrows(SyncTransportError.stalePermit) { try await find() }
        XCTAssertEqual(scans.count, count)
    }

    /// One call at a time, and `stop` waits for the one that runs, which gives no answer any more.
    func testStoppingEndsWhatRuns() async throws {
        try await restorable("A")
        try await restore()
        r.transport.pageSize = 1
        let hold = r.transport.holdNext(.scanZone, after: 1), running = Task { try await find() }, waiting = Task { try await find() }
        await hold.reached()
        XCTAssertEqual(try stagedRows, 1)
        await reader.stop()
        for task in [running, waiting] {
            do {
                _ = try await task.value
                XCTFail("it answered")
            } catch {}
        }
        XCTAssertEqual(try r.vault.syncRestoreRows().count, 0)
        XCTAssertEqual(scans.count, 1)
        // The next one starts anew, also on its own transport.
        try await openReader()
        let again = try await find()
        XCTAssertEqual(try preview(again).members, ["A"])
        // One that is stopped late leaves the gate to the next one.
        let late = reader!
        reader = nil
        try await openReader()
        await late.stop()
        let next = r.transport.holdNext(.scanZone), last = Task { try await find() }
        await next.reached()
        r.vault.deviceAccess.invalidateAccount()
        await next.cancelled()
        guard case .failure = await last.result else { return XCTFail("it answered") }
    }
}
