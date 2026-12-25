import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c items 16, 17, 19, 21, 22 and 23: Credentials to Change after a confirmation and a rename, the newer-format
/// retry's set-aside marker, failure isolation in the build loop, an update back to its base, and rename cycles
/// in the name plan. Synthetic values only.
final class SyncFollowUpRecordTests: SyncConflictTestCase {
    /// #464 Astra R1-7: an edit built under epoch 1 and confirmed after B's departure, by its send or by its fetched
    /// copy, joins what B could read, so a later version keeping that value is no replacement.
    func testAConfirmedVersionsValuesJoinTheDeparturesThatCouldReadIt() async throws {
        for fetched in [false, true] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("confirmed after departure \(fetched)")
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
                "SYNTHETIC-CONFIRMED", value: "synthetic-old"))), [.applied])
            let id = try credentialID(library, item)
            _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-CONFIRMED", value: "synthetic-edit"),
                                                       using: .allow)
            let edit = try XCTUnwrap(try build(library, macs).first, "built under epoch 1")
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            if fetched {
                XCTAssertEqual(try receive(library, macs, arrival(edit)), [.confirmed])
            } else {
                try confirm(library, [edit])
            }
            let later = try macs.item("A", item, ["A": 2, "Here": edit.vector.counter(for: try here(macs))],
                                      content: Macs.credential("SYNTHETIC-CONFIRMED", value: "synthetic-edit"),
                                      firstEpoch: 2, wrapEpoch: 2)
            XCTAssertEqual(try receive(library, macs, later), [.applied])
            XCTAssertEqual(try entry(library, item)?.replacementSaved, false,
                           fetched ? "the fetched copy confirmed it" : "the send confirmed it")
        }
    }

    /// #467 Fable R1-3: an edit built under epoch 1 whose confirmation was lost, then retired by A's later version
    /// that took it in, joins what B could read too: CloudKit held it.
    func testABuiltVersionThatADominatingArrivalRetiresJoinsTheDepartures() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("retired after departure")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-RETIRED", value: "synthetic-old"))), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-RETIRED", value: "synthetic-edit"),
                                                   using: .allow)
        let edit = try XCTUnwrap(try build(library, macs).first, "built under epoch 1, its confirmation lost")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let later = try macs.item("A", item, ["A": 2, "Here": edit.vector.counter(for: try here(macs))],
                                  content: Macs.credential("SYNTHETIC-RETIRED", value: "synthetic-edit"),
                                  firstEpoch: 2, wrapEpoch: 2)
        XCTAssertEqual(try receive(library, macs, later), [.applied])
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [], "retired")
        XCTAssertEqual(try entry(library, item)?.replacementSaved, false, "B could read the retired edit")
    }

    /// #464 Astra R1-10: a rename that applies above the departure's last epoch shows in Credentials to Change.
    func testCredentialsToChangeShowTheNameOfARenameOutsideTheDeparturesEpochs() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("renamed later")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-BEFORE"))), [.applied])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try entry(library, item)?.name, "SYNTHETIC-BEFORE")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: Macs.credential(
            "SYNTHETIC-AFTER"), firstEpoch: 2, wrapEpoch: 2)), [.applied])
        XCTAssertEqual(try entry(library, item)?.name, "SYNTHETIC-AFTER")
    }

    /// R4 Fable R1-9 = Astra R1-6: a newer-format hold set aside on its retry keeps the Ignore the person chose for
    /// the same record.
    func testTheNewerFormatRetryKeepsAnIgnoredSetAsideRecord() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("ignored newer")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-IGNORED"))), [.applied])
        let invalid = try macs.item("A", item, ["A": 2], content: Data("{}".utf8))
        try library.store.writeSyncTables {
            try $0.hold(SyncInboundItem(version: invalid.version, wrapEpoch: 1, systemFields: Data([3])), reason: .newerFormat)
        }
        let name = SyncRecordName.item(item).text
        try library.vault.setSyncRecordsAside([SyncSetAsideRecord(recordName: name, systemFields: Data([3]))])
        XCTAssertEqual(try library.vault.ignoreSyncSetAsideRecords(using: .allow), [name])
        let context = try macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try library.vault.retrySyncNewerFormats(context: context), [.setAside])
        XCTAssertEqual(try library.vault.syncSetAsideRecords(),
                       [SyncSetAsideRecord(recordName: name, systemFields: Data([3]), ignored: true)])
    }

    /// #467 Astra R1-6 = Fable R1-4: another record that came under the name later is the one set aside, with the Ignore the
    /// person chose for it, so a send or a repair goes over that one. Only a marker that does not open is replaced.
    func testTheNewerFormatRetryLeavesTheMarkerOfALaterRecord() async throws {
        for isDamaged in [false, true] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("later marker"), name = SyncRecordName.item(item).text
            let invalid = try macs.item("A", item, ["A": 1], content: Data("{}".utf8))
            try library.store.writeSyncTables {
                try $0.hold(SyncInboundItem(version: invalid.version, wrapEpoch: 1, systemFields: Data([3])), reason: .newerFormat)
            }
            let later = SyncSetAsideRecord(recordName: name, systemFields: Data([4]), ignored: true)
            try library.vault.setSyncRecordsAside([later])
            if isDamaged {
                try await library.store.db.write { try $0.execute(sql: #"UPDATE "sync_set_aside" SET "sealed" = x'00'"#) }
            }
            let context = try macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here")
            XCTAssertEqual(try library.vault.retrySyncNewerFormats(context: context), [.setAside])
            XCTAssertEqual(try library.vault.syncSetAsideRecords(),
                           [isDamaged ? SyncSetAsideRecord(recordName: name, systemFields: Data([3])) : later])
        }
    }

    /// #459 Fable R1-6: an item whose intent cannot build (its recycle time does not read) stops only itself. The
    /// next item still builds, the failure is thrown once the pass ends, and the broken intent stays.
    func testOneItemThatFailsToBuildStopsOnlyItself() async throws {
        let (library, macs) = try await makeMember()
        let broken = try library.create("SYNTHETIC-BROKEN", .ask)
        let fine = try library.create("SYNTHETIC-FINE", .ask)
        let item = try itemID(of: try intent(library, credential: broken))
        try library.store.writeSyncTables { tables in
            var intent = try XCTUnwrap(try tables.pendingIntent(item)).value
            intent.recycledAt = "synthetic-not-a-time"
            try tables.saveIntent(intent)
        }
        XCTAssertThrowsError(try build(library, macs))
        let built = try library.vault.syncBuiltVersions().map { try $0.version().itemID }
        XCTAssertEqual(built, [try credentialItem(library, fine)], "the other item built")
        XCTAssertEqual(try intents(library).map(\.credentialID), [broken], "the broken intent stays")
    }

    /// #459 Fable R1-4: an edit undone, and a Hide undone, leave no intent: nothing new to publish.
    func testAnUpdateBackToItsBaseLeavesNoIntent() async throws {
        let (library, macs) = try await makeMember()
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-BACK")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-BACK", value: "synthetic-edit"),
                                                   using: .allow)
        XCTAssertEqual(try intents(library).count, 1)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-BACK", value: "synthetic-value"),
                                                   using: .allow)
        XCTAssertEqual(try intents(library), [], "back to the version it builds on")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try intents(library).count, 1)
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try intents(library), [])
        XCTAssertEqual(try build(library, macs), [])
    }

    /// #467 Astra R2-1: an unhide here meets B's identical unhide as a conflict, and Hidden is chosen again before the
    /// conflict builds (here, while frozen). The change is back at its base, but it is this Mac's side of an open
    /// conflict, so it stays, and the next build after the thaw resolves the conflict automatically with Hidden.
    func testAnUpdateBackToItsBaseKeepsThePendingSideOfAnOpenConflict() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("conflict side kept")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
            "SYNTHETIC-SIDE-KEPT", permission: .hidden))), [.applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        let other = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-SIDE-KEPT"))
        XCTAssertEqual(try receive(library, macs, other), [.conflict])
        XCTAssertEqual(try build(library, macs, frozen: true), [])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try intents(library).count, 1, "this Mac's side of the conflict")
        XCTAssertEqual(try build(library, macs, frozen: true), [])
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item], "one automatic resolution")
        let resolution = try XCTUnwrap(built.first)
        XCTAssertEqual(try object(resolution.content).permission, .hidden)
        XCTAssertEqual(resolution.vector.compare(other.version.vector), .dominates)
        XCTAssertNil(try record(library, item)?.payload.conflicts)
    }

    /// #457 Astra R1-4: a swap of two names, with a third item claiming one of them under a lower record name. The
    /// swap is a cycle that can always apply, so it is reserved first, and only the outside claimant is held.
    func testARenameCycleIsReservedBeforeALowerOutsideClaimant() async throws {
        let (library, macs) = try await makeMember()
        let first = Macs.id("cycle first"), second = Macs.id("cycle second")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", first, ["A": 1], content: Macs.credential("SYNTHETIC-P")),
                                   try macs.item("A", second, ["A": 1], content: Macs.credential("SYNTHETIC-Q"))),
                       [.applied, .applied])
        let firstName = SyncRecordName.item(first).text
        let outside = try XCTUnwrap((0..<64).map { Macs.id("outside \($0)") }
            .first { SyncRecordName.item($0).text < firstName }, "a lower record name")
        let outcomes = try receive(library, macs,
                                   try macs.item("A", first, ["A": 2], content: Macs.credential("SYNTHETIC-Q")),
                                   try macs.item("A", second, ["A": 2], content: Macs.credential("SYNTHETIC-P")),
                                   try macs.item("A", outside, ["A": 1], content: Macs.credential("SYNTHETIC-Q")))
        XCTAssertEqual(outcomes, [.applied, .applied, .collision])
        XCTAssertEqual(try library.vault.syncCollisions().map(\.itemID), [outside])
    }

    /// #457 Astra R1-8: a member whose `sync_records` holds a remote group and a group created here exports a backup
    /// with both, and another member that already holds the remote group imports it: only the group it lacks is
    /// created here, and the remote one is not duplicated.
    func testBackupExportAndImportReadTheGroupRowsOfAMember() async throws {
        let (source, macs) = try await makeMember()
        let remote = Macs.id("remote group")
        XCTAssertEqual(try receive(source, macs, try group(macs, "B", remote, ["B": 1], "SYNTHETIC-REMOTE")), [.applied])
        try source.vault.createCredentialGroup("SYNTHETIC-LOCAL", using: .allow)
        XCTAssertEqual(Set(try source.vault.listCredentialGroups()), ["SYNTHETIC-REMOTE", "SYNTHETIC-LOCAL"])
        let backup = try source.vault.exportBackup(using: .allow)

        let (library, _) = try await makeMember()
        XCTAssertEqual(try receive(library, macs, try group(macs, "B", remote, ["B": 1], "synthetic-remote")), [.applied])
        let plan = try library.vault.planBackupImport(backup.fileBytes, recoveryKey: backup.recoveryKey.groupedText,
                                                      renameSuffix: backupRenameSuffix)
        _ = try library.vault.commitBackupImport(plan, using: .allow)
        XCTAssertEqual(Set(try library.vault.listCredentialGroups()), ["synthetic-remote", "SYNTHETIC-LOCAL"])
        let created = try intents(library).filter { $0.kind == SyncItemKind.group.rawValue }.map { try groupObject($0.revision) }
        XCTAssertEqual(created.map(\.name), ["SYNTHETIC-LOCAL"], "only the group this member lacked")
    }

    // MARK: Helpers

    private func withdraw(_ library: SyncPermissionLibrary, _ macs: Macs) throws {
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(),
                                                                     here: "Here"))
    }

    private func entry(_ library: SyncPermissionLibrary, _ itemID: SyncID) throws -> SyncExposureEntry? {
        try library.vault.syncCredentialsToChange().first?.entries.first { $0.itemID == itemID }
    }

    private func credentialItem(_ library: SyncPermissionLibrary, _ id: String) throws -> SyncID {
        try XCTUnwrap(try library.store.readSyncTables { try $0.itemRecord(credentialID: id)?.itemID })
    }
}
