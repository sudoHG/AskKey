import CryptoKit
import GRDB
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What `Vault.syncMembers` says of the other Macs: who has not caught up, and what the person is told until it is dismissed
/// (credential-sync spec → Local storage; Mac App and copy). Synthetic values only.
final class SyncMemberNoticeTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    private func names(_ mac: Mac) throws -> [String] { try mac.vault.syncMembers().entries.map(\.name) }

    private func notUpdated(_ mac: Mac) throws -> [String] {
        let members = try mac.vault.syncMembers()
        return members.entries.filter { members.notUpdated.contains($0.admission) }.map(\.name)
    }

    private func notices(_ mac: Mac) throws -> [String] {
        let members = try mac.vault.syncMembers()
        func name(_ admission: SyncDigest) -> String { members.entries.first { $0.admission == admission }?.name ?? "?" }
        return members.notices.map { notice in
            switch notice {
            case .joined(let admission): "\(name(admission)) joined"
            case .recoveryKeyChanged(let member, _): "\(name(member)) changed the key"
            case .restoredFromOlderCopy: "an older copy"
            case .ended: "ended"
            }
        }
    }

    private func dismiss(_ index: Int, on mac: Mac) throws {
        try mac.vault.dismissSyncNotice(mac.vault.syncMembers().notices[index])
    }

    private func damage(_ key: String, on mac: Mac) throws {
        try mac.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = ?"#, [key])
    }

    // MARK: Statements about the recovery key

    private func key(_ seed: UInt8) throws -> SyncRecoveryKey {
        try SyncRecoveryKey(secret: Data(repeating: seed, count: 16), libraryID: Mac.libraryID)
    }

    /// Sets the key `seed`, or replaces the one that is set.
    private func setKey(_ seed: UInt8, by mac: Mac, replacing: Bool = false) async throws {
        let key = try key(seed), operation = replacing ? SyncApprovedOperation.replaceRecoveryKey(key.publicKeys) : .setRecoveryKey(key.publicKeys)
        try await mac.coordinator.append(approvedBy: try await mac.grant(operation)) { pass in
            guard replacing else {
                return SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
            }
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .recovery(.replace(key.publicKeys, newEpoch: epoch)),
                                  epochKeys: pass.keyring.epochKeys.merging([epoch: SymmetricKey(size: .bits256)]) { $1 }, recoveryKey: key)
        }
    }

    /// Removes `target` and does `change` to the recovery key.
    private func remove(_ target: Mac, by mac: Mac, _ change: SyncStatement.RecoveryKeyChange) async throws {
        let target = try target.admission
        try await mac.coordinator.append { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .remove(target: target, exposure: .replacedOrReset, newEpoch: epoch, departed: [], recoveryKey: change),
                                  epochKeys: pass.keyring.epochKeys.merging([epoch: SymmetricKey(size: .bits256)]) { $1 })
        }
    }

    // MARK: Not updated yet

    func testAMemberIsNotUpdatedUntilItsHeadIsAtTheTip() async throws {
        let macs = try await library("A", "B", "C"), (a, b, c) = (macs[0], macs[1], macs[2])
        XCTAssertEqual(try notUpdated(a), ["B", "C"], "no head was seen, and this Mac is not on the list itself")
        XCTAssertEqual(try a.vault.syncMembers().ownAdmission, try a.admission)
        for mac in [b, c] { insert(try await mac.head()) }
        try await a.coordinator.refresh()
        XCTAssertEqual(try notUpdated(a), [])
        insert(try await a.head())
        try await b.coordinator.refresh()
        XCTAssertEqual(try notUpdated(b), [], "the founder's too")

        // Whoever has not followed the last statement is behind, until its next head.
        try await a.rotate()
        XCTAssertEqual(try notUpdated(a), ["B", "C"])
        try await b.coordinator.refresh()
        insert(try await b.head())
        try await a.coordinator.refresh()
        XCTAssertEqual(try notUpdated(a), ["C"])
        try await c.coordinator.refresh()
        insert(try await c.head())
        try await a.coordinator.refresh()
        XCTAssertEqual(try notUpdated(a), [])

        // One under an epoch that this Mac does not have is ahead, whatever the last one that opened says.
        try await a.rotate()
        XCTAssertEqual(try notUpdated(a), ["B", "C"])
        insert(try await b.head(epoch: 4))
        try await a.coordinator.refresh()
        XCTAssertEqual(try notUpdated(a), ["C"])
        for mac in [b, c] {
            try await mac.coordinator.refresh()
            insert(try await mac.head())
        }
        try await a.coordinator.refresh()
        XCTAssertEqual(try notUpdated(a), [])

        // A row without a claim, and one that does not open.
        try a.vault.store.writeSyncTables { try $0.saveHeadClaim(SyncHeadRow(), of: try b.admission) }
        XCTAssertEqual(try notUpdated(a), ["B"])
        try a.write(#"UPDATE "sync_heads" SET "sealed" = x'00' WHERE "member" = ?"#, [try c.admission.rawValue])
        XCTAssertEqual(try notUpdated(a), ["B", "C"])

        // A Mac that is gone is not waited for.
        try await a.remove(c.admission)
        XCTAssertEqual(try notUpdated(a), ["B"])
        XCTAssertEqual(try names(a), ["A", "B", "C"])
    }

    // MARK: Who writes the list

    /// What a Mac has read while it joins goes when the join ends without a membership.
    func testAJoiningMacWritesNoList() async throws {
        let a = try mac("A"), b = try mac("B"), c = try mac("C"), transcript = Mac.transcript("B")
        try await a.found()
        try await a.add(b)
        let earlier = SyncMemberList([.init(library: Mac.libraryID, admission: Mac.digest("earlier"), device: b.card.deviceID, name: "Synthetic Mac",
                                            admittedAt: Date(timeIntervalSince1970: 1_700_000_000), position: 3, signer: try a.admission,
                                            departure: .left, isOnPath: true)],
                                     chains: [Mac.libraryID: .init(tip: 4, recoveryKeyChange: nil, astray: [])])
        try b.vault.store.writeSyncTables { try $0.saveMembers(earlier.entries, chain: earlier.chains[Mac.libraryID], of: Mac.libraryID) }
        try b.begin()
        let joined = try await b.coordinator.join(transcript: transcript, addedBy: a.card)
        XCTAssertTrue(joined)
        try await b.coordinator.refresh()
        XCTAssertNotNil(try b.vault.syncBinding()?.admission)
        XCTAssertEqual(try b.vault.syncMemberList(), earlier)
        let grant = try await b.authorization.cancellationGrant(in: Mac.libraryID, until: b.clock.now().addingTimeInterval(60),
                                                                clock: b.clock, reason: "synthetic")
        _ = try await b.coordinator.append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.joinCancelled, finalHead: nil)) }
        XCTAssertEqual(try b.vault.syncBinding()?.state, .left)
        XCTAssertEqual(try b.vault.syncMemberList(), earlier, "from when it was a member")

        try await a.coordinator.refresh()
        try await a.add(c)
        try c.begin()
        let isAdded = try await c.coordinator.join(transcript: Mac.transcript("C"), addedBy: a.card)
        XCTAssertTrue(isAdded)
        XCTAssertEqual(try c.vault.syncMemberList(), SyncMemberList())
        try c.becomeMember()
        try await c.coordinator.refresh()
        XCTAssertEqual(try names(c), ["A", "B", "C"])
    }

    // MARK: Joined

    func testWhoJoinedAfterThisMacIsToldOnce() async throws {
        let macs = try await library("A", "B"), (a, b) = (macs[0], macs[1]), c = try mac("C"), d = try mac("D")
        XCTAssertEqual(try notices(a), [], "it added B itself")
        XCTAssertEqual(try notices(b), [], "A was there before it, and its own Add is no news")
        try await a.add(c)
        try await c.join(addedBy: a)
        try await c.leave()
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncMembers().entries.last?.departure, .left)
        XCTAssertEqual(try notices(b), ["C joined"], "also once it has left again")
        try await a.coordinator.refresh()
        try await a.add(d)
        try await b.coordinator.refresh()
        XCTAssertEqual(try notices(b), ["C joined", "D joined"])
        XCTAssertEqual(try notices(a), [])

        try dismiss(0, on: b)
        XCTAssertEqual(try notices(b), ["D joined"])
        try await b.relaunch()
        try b.library.reopen()
        try b.vault.beginManagementSession(using: .allow)
        try await b.relaunch()
        try await b.coordinator.refresh()
        XCTAssertEqual(try notices(b), ["D joined"], "for good")
        XCTAssertEqual(try names(b), ["A", "B", "C", "D"])
    }

    // MARK: The recovery key

    func testAnotherMacsChangeOfTheRecoveryKeyIsTold() async throws {
        let macs = try await library("A", "B", "C"), (a, b, c) = (macs[0], macs[1], macs[2])
        func read() async throws { for mac in [a, b, c] { try await mac.coordinator.refresh() } }
        try await setKey(1, by: b)
        try await read()
        XCTAssertEqual(try notices(a), ["B changed the key"], "set")
        XCTAssertEqual(try notices(b), ["C joined"], "it did that itself")
        XCTAssertEqual(try notices(c), ["B changed the key"])
        try dismiss(0, on: a)
        XCTAssertEqual(try notices(a), [])
        try await setKey(2, by: b, replacing: true)
        try await read()
        XCTAssertEqual(try notices(a), ["B changed the key"], "another one, after the first was dismissed")
        try await setKey(3, by: a, replacing: true)
        try await read()
        XCTAssertEqual(try notices(a), [], "its own is the last")
        XCTAssertEqual(try notices(b), ["C joined", "A changed the key"], "the oldest first")
        let d = try mac("D")
        try await c.add(d)
        try await d.join(addedBy: c)
        XCTAssertEqual(try notices(d), [], "all of it was before this Mac")
        // The setter's Remove clears the key, and one of another Mac keeps it.
        try await remove(d, by: c, .keep)
        try await read()
        XCTAssertEqual(try notices(b), ["C joined", "A changed the key", "D joined"])
        try await remove(a, by: b, .clear)
        try await c.coordinator.refresh()
        XCTAssertEqual(try notices(c), ["B changed the key"], "cleared with a Remove")
        XCTAssertEqual(try notices(b), ["C joined", "D joined"])
    }

    /// A Rotate clears the key of a Mac that left, which nobody decided.
    func testARotateIsNoChangeOfTheRecoveryKey() async throws {
        let macs = try await library("A", "B", "C"), (a, b, c) = (macs[0], macs[1], macs[2])
        try await setKey(1, by: c)
        try await b.coordinator.refresh()
        try dismiss(0, on: b)
        XCTAssertEqual(try notices(b), ["C changed the key"], "C joined was dismissed")
        try dismiss(0, on: b)
        try await a.coordinator.refresh()
        try await c.coordinator.refresh()
        try await c.leave()
        try await a.coordinator.refresh()
        try await b.coordinator.refresh()
        let pass = try await b.pass
        XCTAssertEqual(pass.chain.tip.body.clearsRecoveryKey, true)
        XCTAssertEqual(pass.chain.tip.kind, .rotate)
        XCTAssertEqual(try notices(b), [])
    }

    // MARK: An older copy

    /// Every row that sync has on `mac`.
    private func copy(_ mac: Mac) throws -> [(sql: String, rows: [StatementArguments])] {
        try mac.vault.store.db.read { db in
            try SyncTable.allCases.map { table in
                let rows = try Row.fetchAll(db, sql: "SELECT * FROM \"\(table.rawValue)\"")
                let marks = rows.first.map { Array(repeating: "?", count: $0.count).joined(separator: ", ") } ?? ""
                return ("INSERT INTO \"\(table.rawValue)\" VALUES (\(marks))", rows.map { StatementArguments($0.databaseValues) })
            }
        }
    }

    private func restore(_ copy: [(sql: String, rows: [StatementArguments])], on mac: Mac) throws {
        try mac.vault.store.db.write { db in
            for table in SyncTable.allCases { try db.execute(sql: "DELETE FROM \"\(table.rawValue)\"") }
            for table in copy { for row in table.rows { try db.execute(sql: table.sql, arguments: row) } }
        }
    }

    private func sendHead(_ mac: Mac) async throws {
        mac.clock.advance(by: 60)
        try await mac.sync()
    }

    func testAnOlderCopySaysSoOnce() async throws {
        let macs = try await library("A", "B"), (a, b) = (macs[0], macs[1])
        try b.create("SYNTHETIC-ONE")
        try await sendHead(b)
        let older = try copy(b)
        XCTAssertNotNil(try b.keptHead(b.admission))
        try b.create("SYNTHETIC-TWO")
        try await sendHead(b)
        XCTAssertEqual(try notices(b), [], "it knows what it sent")
        try await a.coordinator.refresh()
        try await a.add(mac("C"))

        try restore(older, on: b)
        try await b.relaunch()
        XCTAssertEqual(try notices(b), [])
        try await b.coordinator.refresh()
        XCTAssertEqual(try notices(b), ["C joined", "an older copy"], "it has caught up with C too")
        try await a.coordinator.refresh()
        try await a.add(mac("D"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try notices(b), ["C joined", "an older copy", "D joined"], "in the order that it all happened")
        try await b.relaunch()
        try dismiss(1, on: b)
        XCTAssertEqual(try notices(b), ["C joined", "D joined"])
        try await sendHead(b)
        try await b.relaunch()
        try await sendHead(b)
        XCTAssertEqual(try notices(b), ["C joined", "D joined"], "once")

        // A copy from before this Mac's first head knows of none.
        try b.write(#"DELETE FROM "sync_heads" WHERE "member" = ?"#, [try b.admission.rawValue])
        try stage([record(.head(b.member.headID))], on: b)
        try await b.coordinator.refresh()
        XCTAssertEqual(try notices(b).last, "an older copy")
    }

    /// CloudKit may have a head whose answer was lost, and this Mac knows that it was sent.
    func testAHeadWhoseAnswerWasLostIsNoOlderCopy() async throws {
        for error in [SyncTransportError.timedOut, .other] {
            try await startOver()
            let b = try await library("A", "B")[1]
            for name in ["SYNTHETIC-ONE", "SYNTHETIC-TWO"] {
                let count = name == "SYNTHETIC-ONE" ? 1 : 2, before = try b.keptHead(b.admission)?.counter ?? 0
                try b.create(name)
                try await b.coordinator.refresh()
                _ = try await b.coordinator.sendBatch()
                b.clock.advance(by: 60)
                b.transport.failNext(.send, with: error, after: 1)
                try await b.send()
                XCTAssertNotEqual(try b.keptHead(b.admission)?.versions.count, count, "its answer was lost")
                try await b.relaunch()
                // As it is there, or CloudKit would refuse the next one over it.
                let sent = try record(.head(b.member.headID))
                try b.vault.stageSyncPage(SyncInboundPage(records: [sent]), binding: XCTUnwrap(b.vault.syncBinding()?.id))
                try await b.coordinator.refresh()
                let read = try XCTUnwrap(b.keptHead(b.admission))
                XCTAssertGreaterThan(read.counter, before, "\(error)")
                XCTAssertEqual(read.versions.count, count, "\(error)")
                XCTAssertEqual(try notices(b), [], "\(error)")
            }
        }
    }

    /// Nothing says what a row held that does not open, and a head that was set aside is known.
    func testWhatThisMacCannotTellIsNoOlderCopy() async throws {
        let b = try await library("A", "B")[1]
        try b.create("SYNTHETIC-ONE")
        try await sendHead(b)
        let head = try record(.head(b.member.headID)), binding = try XCTUnwrap(b.vault.syncBinding()?.id)
        try b.write(#"UPDATE "sync_heads" SET "sealed" = x'00' WHERE "member" = ?"#, [try b.admission.rawValue])
        try stage([head], on: b)
        try await b.coordinator.refresh()
        let kept = try XCTUnwrap(b.keptHead(b.admission))
        XCTAssertEqual(try notices(b), [])

        // It names another original for a branch than the branch here has.
        let item = try b.item("SYNTHETIC-ONE"), branch = SyncHead.Branch(originID: .random(), branchID: item)
        let naming = try await b.signedHead(kept.counter + 1, listing: kept.versions, branches: [branch])
        try b.vault.handOverSyncHead(naming, binding: binding)
        var settlement = SyncHeadSettlement()
        settlement.read[try b.admission] = (naming, Data())
        try b.vault.settleSyncHeads(settlement, binding: binding)
        XCTAssertEqual(try b.vault.setAsideSyncHeadsOverBranches(binding: binding), [try b.admission])
        try b.vault.settleSyncHeads(settlement, binding: binding)
        XCTAssertEqual(try notices(b), [], "judged again, not found anew")
    }

    // MARK: Without the chain

    /// What the members' row and the binding say needs no key and no iCloud.
    func testTheListOutlivesTheChain() async throws {
        let macs = try await library("A", "B", "C"), (a, b, c) = (macs[0], macs[1], macs[2])
        insert(try await a.head())
        try await c.coordinator.refresh()
        XCTAssertEqual(try notUpdated(c), ["B"])
        try await a.add(mac("D"))
        for mac in [b, c] { try await mac.coordinator.refresh() }
        await b.coordinator.stop()
        b.vault.deviceAccess.invalidateAccount()
        XCTAssertEqual(try names(b), ["A", "B", "C", "D"], "signed out")
        XCTAssertEqual(try notices(b), ["C joined", "D joined"])
        b.openGate()
        try await b.relaunch()

        try await a.coordinator.refresh()
        try await a.remove(b.admission)
        try await b.coordinator.refresh()
        var members = try b.vault.syncMembers()
        XCTAssertEqual(try b.vault.syncBinding()?.state, .removed)
        XCTAssertEqual(members.entries.first { $0.admission == members.ownAdmission }?.departure, .removed(by: try a.admission))
        XCTAssertEqual(try names(b), ["A", "B", "C", "D"])
        XCTAssertFalse(members.isEndDismissed)
        try b.vault.dismissSyncNotice(.ended)
        try dismiss(0, on: b)
        members = try b.vault.syncMembers()
        XCTAssertTrue(members.isEndDismissed)
        XCTAssertEqual(try notices(b), ["D joined"])

        // Another binding of the same library, and one of another library.
        try b.vault.store.writeSyncTables { try $0.deleteIdentityState() }
        XCTAssertTrue(try b.vault.syncMembers().isEndDismissed)
        _ = try b.vault.beginSyncBinding(libraryID: Mac.libraryID, userRecordName: Mac.account)
        members = try b.vault.syncMembers()
        XCTAssertEqual(try names(b), ["A", "B", "C", "D"])
        XCTAssertFalse(members.isEndDismissed)
        XCTAssertNil(members.ownAdmission)
        XCTAssertEqual(members.notices, [])
        try b.vault.store.writeSyncTables { try $0.endBinding(.left) }
        _ = try b.vault.beginSyncBinding(libraryID: Mac.id("another library"), userRecordName: Mac.account)
        members = try b.vault.syncMembers()
        XCTAssertEqual(members.libraryID, Mac.id("another library"))
        XCTAssertEqual(members.entries, [])

        // A row that does not open counts as none until the next pass.
        try damage("members", on: c)
        XCTAssertEqual(try names(c), [])
        XCTAssertEqual(try notices(c), [])
        try await c.coordinator.refresh()
        XCTAssertEqual(try names(c), ["A", "B", "C", "D"])
        XCTAssertEqual(try notices(c), ["D joined"])
        XCTAssertEqual(try notUpdated(c), ["A", "D"], "A's head is behind the tip, which is there again")
        try damage("binding", on: c)
        XCTAssertEqual(try c.vault.syncMembers(), SyncMembers())
    }

    func testADismissalNeedsTheManagementSession() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], notice = try XCTUnwrap(b.vault.syncMembers().notices.first)
        b.vault.endManagementSession()
        XCTAssertThrowsError(try b.vault.dismissSyncNotice(notice))
        XCTAssertEqual(try notices(b), ["C joined"])
        try b.vault.beginManagementSession(using: .allow)
        try b.vault.dismissSyncNotice(.ended)
        XCTAssertFalse(try b.vault.syncMembers().isEndDismissed, "the binding stands")
        for _ in 0..<2 { try b.vault.dismissSyncNotice(notice) }
        XCTAssertEqual(try notices(b), [])
        XCTAssertEqual(try b.vault.syncBinding()?.dismissed?.count, 1)
    }
}
