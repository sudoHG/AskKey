import CryptoKit
import GRDB
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The records that a Mac which joins needs: statements with their envelopes, and the recovery envelope.
extension SyncRepairTests {
    /// A and B, which A added, and then a Rotate, with a credential in it.
    private func chain() async throws -> (macs: [Mac], logs: [SyncSendLog], statements: [SyncStatement]) {
        let macs = try await library("A", "B")
        for mac in macs { mac.leavesOutOwnSaves = true }
        try macs[0].create(Self.one)
        try await macs[0].rotate()
        try await assertSame(macs)
        let logs = [try await macs[0].logged(), try await macs[1].logged()]
        try await assertSame(macs)
        for log in logs { log.clear() }
        return (macs, logs, try await macs[0].pass.chain.path)
    }

    /// What was sent other than heads.
    private func saves(_ log: SyncSendLog) -> [[SyncRecordName]] {
        log.batches.map { $0.saves.map(\.name) }.filter { !$0.allSatisfy { $0.recordType == .head } }
    }

    private func membershipKey(_ mac: Mac) async throws -> SymmetricKey {
        SyncKeys.membershipRecordKey(membershipKey: try await mac.pass.keyring.membershipKey, libraryID: Mac.libraryID)
    }

    /// The record has the same statement, sealed anew, with its envelopes and its tag.
    private func assertSaved(_ name: SyncRecordName, as whole: SyncFetchedRecord, for mac: Mac, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let there = try record(name), key = try await membershipKey(mac)
        func statement(_ record: SyncFetchedRecord) throws -> Data? {
            guard let body = record.body, case .current(let statement) = try SyncStatement.open(
                record: body, name: name, libraryID: Mac.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                enrollmentTag: record.enrollmentTag, membershipRecordKey: key) else { return nil }
            return statement.bytes
        }
        XCTAssertNotNil(try statement(there), message, file: file, line: line)
        XCTAssertEqual(try statement(there), try statement(whole), message, file: file, line: line)
        XCTAssertEqual([there.envelopes, there.enrollmentTag], [whole.envelopes, whole.enrollmentTag], message, file: file, line: line)
    }

    /// Missing, or of no use to a Mac that joins: one of the members saves it again, alone and with every field, and then C
    /// joins over it. The tip stays as it is.
    func testAStatementThatIsMissingOrDamagedIsSavedAgain() async throws {
        typealias Change = (inout SyncFetchedRecord, SyncStatement, SymmetricKey) throws -> Void
        let damages: [(String, Change?)] = [
            ("missing", nil),
            ("no envelopes", { record, _, _ in record.envelopes = nil }),
            ("other envelopes", { record, _, _ in record.envelopes = Data(repeating: 1, count: record.envelopes?.count ?? 0) }),
            ("another signature", { record, statement, key in
                var bytes = statement.bytes
                bytes[statement.signedBytes.count] ^= 1
                record.body = try SyncStatement(bytes: bytes).sealed(membershipRecordKey: key)
            })
        ]
        // Each statement is missing once and damaged in one way, and each Mac comes first.
        let cases = [(0, 0, 0), (0, 1, 1), (0, 2, 0), (1, 0, 1), (2, 1, 0), (3, 2, 1)]
        for (damage, index, first) in cases {
            try await startOver()
            let (macs, logs, statements) = try await chain(), statement = statements[index], order = [macs[first], macs[1 - first]]
            let (what, change) = damages[damage], message = "\(what), \(index), \(first)"
            let whole = try record(statement.recordName), tip = try record(.tip)
            if let change {
                var record = whole
                try change(&record, statement, try await membershipKey(macs[0]))
                insert(record)
            } else {
                server.deleteRecord(named: whole.name, in: Mac.libraryID)
            }
            for _ in 0..<2 { for mac in order { try await mac.sync() } }
            XCTAssertEqual(saves(logs[first]), [[statement.recordName]], message)
            XCTAssertEqual(logs[first].batches.first { $0.saves.first?.name == statement.recordName }?.atomic, false, message)
            XCTAssertEqual(saves(logs[1 - first]), [], message)
            try await assertSaved(statement.recordName, as: whole, for: macs[0], message)
            XCTAssertEqual(try record(.tip), tip, message)
            for mac in macs { XCTAssertEqual(try mac.setAside, [], message) }

            let c = try mac("C")
            try await macs[1 - first].add(c)
            try await c.join(addedBy: macs[1 - first])
            try await assertSame(macs + [c], ["\(Self.one) = synthetic-value, ask"], message)
        }
    }

    /// Two at once, and a server that goes on: one repair by each member in an hour, and the status says so.
    func testAStatementIsRepairedOnceInAnHour() async throws {
        let (macs, logs, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
        server.deleteRecord(named: name.text, in: Mac.libraryID)
        for mac in macs { try await mac.coordinator.refresh() }
        for mac in macs {
            let status = try await mac.status
            XCTAssertEqual([status.repairCount, status.waitingCount, status.repeatedRepairCount], [1, 0, 0])
        }
        for mac in macs { try await mac.send() }
        XCTAssertEqual(logs.map { saves($0).count }, [1, 1])
        try await assertSaved(name, as: whole, for: a)
        for mac in macs { let count = try await mac.status.repairCount; XCTAssertEqual(count, 0) }

        for step in 1..<24 {
            advance(macs, by: 300)
            for mac in macs {
                server.deleteRecord(named: name.text, in: Mac.libraryID)
                if step == 6 { try await mac.relaunch() }
                try await mac.sync()
                let status = try await mac.status
                XCTAssertEqual(status.repeatedRepairCount, step < 12 ? 0 : 1, "step \(step)")
            }
        }
        XCTAssertEqual(logs.map { saves($0).count }, [2, 2])
        for _ in 0..<2 {
            advance(macs, by: 3_600)
            try await assertSame(macs)
        }
        try await assertSaved(name, as: whole, for: a)
        for mac in macs {
            let status = try await mac.status
            XCTAssertEqual([status.repairCount, status.repeatedRepairCount], [0, 0])
        }
    }

    /// It comes before everything that this Mac has to send, but for a restriction and what goes in one batch with that.
    func testAStatementGoesBeforeAllButARestriction() async throws {
        for hides in [false, true] {
            try await startOver()
            let (macs, logs, statements) = try await chain(), a = macs[0], statement = statements[1].recordName
            let one = SyncRecordName.item(try a.item(Self.one)), two = SyncRecordName.item(try a.create("SYNTHETIC-TWO"))
            try await assertSame(macs)
            logs[0].clear()
            server.deleteRecord(named: statement.text, in: Mac.libraryID)
            if hides { try a.set(Self.one, .hidden) }
            try a.change("SYNTHETIC-TWO", to: "synthetic-second")
            try await a.sync()
            XCTAssertEqual(saves(logs[0]), hides ? [[one, two], [statement]] : [[statement], [two]])
            try await assertSame(macs)
        }
    }

    /// The damaged record is gone when its repair comes, so the next one creates it.
    func testAStatementWhoseRecordIsGoneIsCreatedAfterTheHour() async throws {
        let (macs, logs, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
        var stripped = whole
        stripped.envelopes = nil
        insert(stripped)
        try await a.coordinator.refresh()
        server.deleteRecord(named: name.text, in: Mac.libraryID)
        for count in 1...2 {
            for _ in 0..<2 { try await a.send() }
            XCTAssertEqual(saves(logs[0]), Array(repeating: [name], count: count))
            a.clock.advance(by: 3_600)
        }
        try await assertSaved(name, as: whole, for: a)
        try await assertSame(macs)
    }

    /// A read of the whole zone that names all but one statement.
    func testAMissingStatementIsFoundAfterAnExpiredToken() async throws {
        let (macs, logs, statements) = try await chain(), name = statements[1].recordName
        server.deleteRecord(named: name.text, in: Mac.libraryID)
        server.expireChangeTokens(in: Mac.libraryID)
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        XCTAssertEqual(logs.map(\.looks), [[name], []])
        XCTAssertEqual(logs.map(saves), [[[name]], []])
        try await assertSame(macs)
    }

    /// The copy under a statement's name does not open, so it is set aside, and replaced only once the person ignores it.
    func testAStatementThatDoesNotOpenWaitsForAnIgnore() async throws {
        let (macs, logs, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
        var refused = whole
        refused.body = Data(count: 64)
        insert(refused)
        for mac in macs { try await mac.sync() }
        XCTAssertEqual(logs.map(saves), [[], []])
        XCTAssertEqual(try a.setAside, [name.text])
        try a.vault.ignoreSyncSetAsideRecords(using: .allow)
        for mac in macs { try await mac.sync() }
        XCTAssertEqual(logs.map(saves), [[[name]], []])
        try await assertSaved(name, as: whole, for: a)
        for mac in macs { XCTAssertEqual(try mac.setAside, []) }
        try await assertSame(macs)
    }

    /// The tip is the next append's, and what a stored append still sends is that one's.
    func testTheTipAndAStoredAppendAreNotRepaired() async throws {
        let (macs, logs, _) = try await chain(), a = macs[0]
        server.deleteRecord(named: SyncRecordName.tip.text, in: Mac.libraryID)
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        XCTAssertEqual(logs.map(saves), [[], []])
        a.transport.failNext(.send, with: .timedOut)
        _ = try? await a.rotate()
        let statement = try SyncStatement(bytes: try XCTUnwrap(a.stored)), binding = try XCTUnwrap(a.vault.syncBinding()?.id)
        try a.vault.noteSyncMemberRecord(statement.recordName, .missing, binding: binding)
        XCTAssertEqual(try a.vault.syncMemberRepairs(of: [statement.recordName], at: a.clock.now()), [])
    }

    /// The answer to an Add is lost, and then its statement, while the tip that names it stays. The tip settles the Add. The
    /// statement is saved again, or C could not join.
    func testAStatementThatOnlyTheTipNamesIsSavedAgain() async throws {
        let (macs, logs, _) = try await chain(), a = macs[0], c = try mac("C"), consent = try await a.consent(toAdd: c)
        a.transport.failNext(.send, with: .timedOut, after: 1)
        await assertThrows(SyncTransportError.timedOut) { try await a.add(c, approvedBy: consent) }
        let added = try SyncStatement(bytes: try XCTUnwrap(a.stored)), name = added.recordName, whole = try record(name)
        server.deleteRecord(named: name.text, in: Mac.libraryID)
        let finished = try await a.coordinator.finishAppend(), status = try await a.status
        XCTAssertEqual(finished, added)
        XCTAssertEqual(status.repairCount, 1)
        logs[0].clear()
        try await a.sync()
        XCTAssertEqual(saves(logs[0]), [[name]])
        try await assertSaved(name, as: whole, for: a)
        try await c.join(addedBy: a)
        try await assertSame(macs + [c], ["\(Self.one) = synthetic-value, ask"])
    }

    /// A copy that waits here may be better than the one that was missing before it.
    func testAStatementWithAStagedCopyIsNotRepaired() async throws {
        let (macs, _, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
        func repairs() throws -> Int { try a.vault.syncMemberRepairs(of: [name], at: a.clock.now()).count }
        try a.vault.noteSyncMemberRecord(name, .missing, binding: try XCTUnwrap(a.vault.syncBinding()?.id))
        XCTAssertEqual(try repairs(), 1)
        try stage([whole], on: a)
        XCTAssertEqual(try repairs(), 0)
        try await a.coordinator.refresh()
        XCTAssertEqual(try repairs(), 0)
    }

    /// Two Macs rotate at the same time, and everyone takes A's. B's statement is of no use to anybody, and A's is.
    func testAStatementOfABranchThatIsNotFollowedIsNotRepaired() async throws {
        let (macs, _, _) = try await chain(), a = macs[0], b = macs[1]
        server.ignoresChangeTags = true
        let hold = a.transport.holdNext(.send, at: .request), task = Task { try await a.rotate() }
        await hold.reached()
        let ofB = try await b.rotate()
        await hold.release()
        let ofA = try await task.value
        server.ignoresChangeTags = false
        for mac in macs { try await mac.coordinator.refresh() }
        for mac in macs {
            let branches = try await mac.coordinator.openForks.flatMap(\.branches)
            try await mac.coordinator.choose(try XCTUnwrap(branches.first { $0.child == ofA.digest }), using: .allow)
            try? await mac.coordinator.refresh()
        }
        try await assertSame(macs)
        let logs = [try await a.logged(), try await b.logged()]
        for statement in [ofA, ofB] { server.deleteRecord(named: statement.recordName.text, in: Mac.libraryID) }
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        XCTAssertEqual(logs.map(saves), [[[ofA.recordName]], []])
        XCTAssertFalse(server.records(in: Mac.libraryID).contains { $0.name == ofB.recordName.text })
        for mac in macs { let count = try await mac.status.repairCount; XCTAssertEqual(count, 0) }
    }

    /// The Mac that keeps the recovery envelope saves it again; the others have none to save.
    func testTheRecoveryEnvelopeIsSavedAgain() async throws {
        let (macs, logs, _) = try await chain(), a = macs[0]
        let key = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: Mac.libraryID)
        let grant = try await a.grant(.setRecoveryKey(key.publicKeys))
        try await a.coordinator.append(approvedBy: grant) { pass in
            SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
        }
        let whole = try XCTUnwrap(server.records(in: Mac.libraryID).first { $0.name.hasPrefix("r_") }), name = whole.name
        try a.vault.store.writeSyncTables { try $0.setState(.recoveryEnvelope, try XCTUnwrap(whole.body)) }
        try await assertSame(macs)
        for log in logs { log.clear() }

        for expires in [false, true] {
            server.deleteRecord(named: name, in: Mac.libraryID)
            if expires { server.expireChangeTokens(in: Mac.libraryID) }
            for mac in macs.reversed() + macs { try await mac.sync() }
            XCTAssertEqual(logs.map { saves($0).flatMap { $0 }.map(\.text) }, [[name], []], "expires: \(expires)")
            XCTAssertEqual(server.records(in: Mac.libraryID).first { $0.name == name }?.body, whole.body)
            for log in logs { log.clear() }
            advance(macs, by: 3_600)
        }
        var other = whole
        other.body = Data(count: 64)
        insert(other)
        for mac in macs { try await mac.sync() }
        XCTAssertEqual(logs.map(saves), [[], []])
        try a.vault.ignoreSyncSetAsideRecords(using: .allow)
        try await a.sync()
        XCTAssertEqual(saves(logs[0]).flatMap { $0 }.map(\.text), [name])
        // Without a key there is none to keep.
        let removal = try await a.grant(.removeRecoveryKey)
        try await a.coordinator.append(approvedBy: removal) { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .recovery(.remove(newEpoch: epoch)),
                                  epochKeys: pass.keyring.epochKeys.merging([epoch: SymmetricKey(size: .bits256)]) { $1 })
        }
        try await a.sync()
        for log in logs { log.clear() }
        server.deleteRecord(named: name, in: Mac.libraryID)
        advance(macs, by: 3_600)
        try await a.sync()
        XCTAssertEqual(saves(logs[0]), [])
    }

    /// A kept envelope that does not read has no repair, and stops none. A staged row of the good one that does not open says
    /// nothing about the record.
    func testARecoveryEnvelopeThatDoesNotOpenHereStopsNothing() async throws {
        let (macs, logs, statements) = try await chain(), a = macs[0], statement = statements[1].recordName
        let key = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: Mac.libraryID)
        let grant = try await a.grant(.setRecoveryKey(key.publicKeys))
        try await a.coordinator.append(approvedBy: grant) { pass in
            SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
        }
        let whole = try XCTUnwrap(server.records(in: Mac.libraryID).first { $0.name.hasPrefix("r_") })
        try a.vault.store.writeSyncTables { try $0.setState(.recoveryEnvelope, try XCTUnwrap(whole.body)) }
        try await assertSame(macs)
        try stage([whole], on: a)
        try a.write(#"UPDATE "sync_inbound" SET "sealed" = x'00'"#)
        try await a.coordinator.refresh()
        var status = try await a.status
        XCTAssertEqual(status.repairCount, 0)
        let staged = try await a.vault.store.db.read { try Int.fetchOne($0, sql: #"SELECT COUNT(*) FROM "sync_inbound""#) }
        XCTAssertEqual(staged, 0)

        try a.vault.store.writeSyncTables { try $0.setState(.recoveryEnvelope, Data("synthetic".utf8)) }
        for name in [whole.name, statement.text] { server.deleteRecord(named: name, in: Mac.libraryID) }
        server.expireChangeTokens(in: Mac.libraryID)
        logs[0].clear()
        for _ in 0..<2 { try await a.sync() }
        XCTAssertEqual(saves(logs[0]), [[statement]])
        status = try await a.status
        XCTAssertEqual(status.repairCount, 0)
    }

    /// A staged copy of a statement does not open, and CloudKit has the record no more when it is asked again.
    func testAStatementWhoseStagedCopyIsDamagedAndGoneIsSavedAgain() async throws {
        let (macs, _, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
        insert(whole)
        try await a.relaunch { [server, vault = a.vault] in
            SyncObservedReads(base: $0, then: {
                try? vault.store.db.write {
                    try $0.execute(sql: #"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE "record_name" = ?"#, arguments: [name.text])
                }
                server.deleteRecord(named: name.text, in: Mac.libraryID)
            })
        }
        try await a.coordinator.refresh()
        let status = try await a.status
        XCTAssertEqual(status.repairCount, 1)
        try await a.send()
        try await assertSaved(name, as: whole, for: a)
    }

    /// Rows of more than one fetch wait: the last one says how the record is now, in whatever order they are read.
    func testTheLastRowOfAStatementDecides() async throws {
        for budget in [SyncStagedRow.budget, 1] {
            for isBack in [true, false] {
                try await startOver()
                let (macs, _, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
                if isBack { try stage([], deletions: [name.text], on: a) }
                try stage([whole], on: a)
                if !isBack { try stage([], deletions: [name.text], on: a) }
                a.budget = budget
                try await a.relaunch()
                try await a.coordinator.refresh()
                let status = try await a.status
                XCTAssertEqual(status.repairCount, isBack ? 0 : 1, "budget \(budget)")
                // CloudKit had it all the time.
                try await assertSame(macs)
                XCTAssertEqual(try record(name), whole)
            }
            // The same for a copy that does not open, before a good one and after it.
            for isBack in [true, false] {
                try await startOver()
                let (macs, _, statements) = try await chain(), a = macs[0], name = statements[1].recordName, whole = try record(name)
                var refused = whole
                refused.body = Data(count: 64)
                try stage(isBack ? [refused, whole] : [whole, refused], on: a)
                a.budget = budget
                try await a.relaunch()
                try await a.coordinator.refresh()
                XCTAssertEqual(try a.setAside, isBack ? [] : [name.text], "budget \(budget)")
            }
        }
    }

    /// B joins over a Found that has lost its envelopes. They are none of B's, but it has nothing whole to save. A has.
    func testAMacWhoseOwnCopyIsNotWholeLeavesTheRepairToAnother() async throws {
        let a = try mac("A"), b = try mac("B")
        try await a.found()
        let name = try await a.pass.chain.path[0].recordName, whole = try record(name)
        try await a.add(b)
        var stripped = whole
        stripped.envelopes = nil
        insert(stripped)
        let before = try record(name)
        try await b.join(addedBy: a)
        for _ in 0..<2 { try await b.sync() }
        XCTAssertEqual(try record(name), before)
        let count = try await b.status.repairCount
        XCTAssertEqual(count, 0, "it could never end here")
        try await a.sync()
        try await assertSaved(name, as: whole, for: a)
        try await assertSame([a, b])
    }

    /// What is to be repaired is of one library, and ends with its binding.
    func testANewBindingHasNoStatementsToRepair() async throws {
        let (macs, _, statements) = try await chain(), b = macs[1], name = statements[1].recordName
        try b.vault.noteSyncMemberRecord(name, .missing, binding: try XCTUnwrap(b.vault.syncBinding()?.id))
        XCTAssertEqual(try b.vault.syncMemberRepairs(of: [name], at: b.clock.now()).count, 1)
        try await macs[0].remove(b.admission)
        try await b.coordinator.refresh()
        _ = try b.vault.beginSyncBinding(libraryID: Mac.id("next library"), userRecordName: Mac.account)
        XCTAssertEqual(try b.vault.syncMemberRepairs(of: [name], at: b.clock.now()), [])
    }

    /// A list of these repairs that does not open is begun anew, and the next look at the record says it again.
    func testADamagedListOfStatementRepairsIsBegunAnew() async throws {
        let (macs, logs, statements) = try await chain(), a = macs[0], name = statements[1].recordName
        for count in 1...2 {
            server.deleteRecord(named: name.text, in: Mac.libraryID)
            try await a.sync()
            XCTAssertEqual(saves(logs[0]), Array(repeating: [name], count: count))
            try a.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = 'repairs'"#)
        }
        try await a.sync()
        try await assertSame(macs)
    }
}
