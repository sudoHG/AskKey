import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// What the commit of a restore puts in the place of what is here (credential-sync spec → Recovery key, rotation and
/// restore). A founded the library that comes, and B writes to it unless a test says otherwise. Synthetic values only.
final class SyncRestoreCommitTests: SyncMergeTestCase {
    private typealias Shown = SyncShownCredential
    private let day: TimeInterval = 24 * 60 * 60
    private let late = Date(timeIntervalSince1970: 4_000_000_000)

    /// This Mac, in no library, and the Macs of another one.
    private func makeRestoring(adding others: [String] = ["B"],
                               now: @escaping () -> Date = Date.init) async throws -> (SyncPermissionLibrary, Macs) {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }), now: now)
        let macs = try Macs(libraryID: .random())
        try await macs.found("A", adding: others)
        return (library, macs)
    }

    /// Stages `items` as a complete scan does, and judges them.
    private func scan(_ library: SyncPermissionLibrary, _ macs: Macs, _ items: [SyncInboundItem],
                      unreadable: Set<SyncID> = [], newer: Set<SyncID> = []) throws -> SyncRestoreInventory {
        let vault = library.vault, eligibility = SyncEligibility(state: try macs.state), tip = try XCTUnwrap(macs.statements.last)
        try vault.clearSyncRestoreStage()
        try vault.stageSyncRestore(Self.records(items))
        let records = try vault.syncRestoreRows().map { row in
            try Self.judged(row, Self.item(vault.syncRestoreRecord(row), of: items), by: eligibility)
        }
        let staged = SyncLibraryInventory(libraryID: macs.libraryID, tip: tip.digest, eligibility: eligibility, records: records,
                                          newerRecords: newer.count) { try Self.item($0.record, of: items) }
        return SyncRestoreInventory(library: staged, tipDate: tip.createdAt, ownDevice: try here(macs), heads: [],
                                    unreadable: unreadable, newer: newer, otherMissing: 0, otherNewer: 0)
    }

    private func commit(_ library: SyncPermissionLibrary, _ macs: Macs, _ preview: SyncRestorePreview,
                        _ inventory: SyncRestoreInventory, session: UInt64? = nil, under permit: SyncAccountPermit? = nil) throws {
        let founder = SyncStatement.Member(card: try XCTUnwrap(macs.identity("Here").frozenCard), headID: Macs.id("the new head"),
                                           displayName: "Here")
        try library.vault.commitSyncRestore(
            preview, with: inventory, founding: library.libraryID, as: founder, userRecordName: "synthetic-account",
            session: session ?? XCTUnwrap(library.vault.managementSessionID), under: permit ?? macs.permit.accountPermit,
            renameSuffix: { $1 == 1 ? "(from \($0))" : "(from \($0) \($1))" })
    }

    /// What the person saw, and its commit.
    @discardableResult
    private func restore(_ library: SyncPermissionLibrary, _ macs: Macs, _ items: [SyncInboundItem],
                         unreadable: Set<SyncID> = [], newer: Set<SyncID> = []) throws -> SyncRestorePreview {
        let inventory = try scan(library, macs, items, unreadable: unreadable, newer: newer)
        let preview = try library.vault.previewSyncRestore(inventory)
        try commit(library, macs, preview, inventory)
        return preview
    }

    private func snapshot(_ library: SyncPermissionLibrary, _ name: String) throws -> (id: String, credential: BackupSnapshot.Credential) {
        let vault = library.vault, used = try vault.listTextCredentials() + vault.listRecycledTextCredentials()
        let id = try XCTUnwrap(used.first { $0.name == name }).id
        return (id, try stored(library, id).snapshotCredential(key: library.library.key))
    }

    /// Everything in the library but the stage.
    private func rows(_ library: SyncPermissionLibrary) throws -> [String: [Row]] {
        try library.store.db.read { db in
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            return try Dictionary(uniqueKeysWithValues: tables.filter { $0 != "sync_inbound" }.map {
                ($0, try Row.fetchAll(db, sql: "SELECT * FROM \"\($0)\" ORDER BY rowid"))
            })
        }
    }

    private func count(_ library: SyncPermissionLibrary, _ table: SyncTable) throws -> Int {
        try library.store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \"\(table.rawValue)\"") } ?? -1
    }

    // MARK: What comes

    /// Each has its times, its expiry and its group, and whoever may read it asks every time or not at all. Nothing that was
    /// here is left, and the founding of the new library has begun.
    func testWhatComesTakesThePlaceOfEverythingHere() async throws {
        let clock = ManualDeviceClock(), recycled = clock.now().addingTimeInterval(-40 * day)
        let (library, macs) = try await makeRestoring(now: clock.now)
        let vault = library.vault
        try local(library, "SYNTHETIC-HERE", "synthetic-here", .allowed, group: "SYNTHETIC-MINE")
        try local(library, "SYNTHETIC-ASK", "synthetic-here", recycled: true)
        try vault.createCredentialGroup("SYNTHETIC-EMPTY-HERE", using: .allow)
        try vault.updateReadApprovalAuthentication(false, using: .allow)
        let items = try [
            remote(macs, "SYNTHETIC-ASK", "synthetic-1"),
            remote(macs, "SYNTHETIC-ALLOW", "synthetic-2", .allowed, group: "SYNTHETIC-TEAM", expiresAt: late),
            remote(macs, "SYNTHETIC-HIDDEN", "synthetic-3", .hidden),
            remote(macs, "SYNTHETIC-BIN", "synthetic-4", .allowed, deletedAt: recycled),
            remote(macs, "SYNTHETIC-HIDDEN-BIN", "synthetic-5", .hidden, deletedAt: recycled),
            macs.item("B", Macs.id("deleted"), ["B": 2], content: nil),
            group(macs, "B", Macs.id("empty"), ["B": 1], "SYNTHETIC-EMPTY"),
            group(macs, "B", Macs.id("removed"), ["B": 1], "SYNTHETIC-REMOVED", present: false),
        ]
        let preview = try restore(library, macs, items)
        XCTAssertEqual([preview.credentialsHere, preview.credentials, preview.openConflicts, preview.missing], [2, 5, 0, 0])
        XCTAssertEqual(preview.members, ["A", "B"])
        XCTAssertEqual(try shown(library), [
            "SYNTHETIC-ASK": .used("synthetic-1"), "SYNTHETIC-HIDDEN": .used("synthetic-3", .hidden),
            "SYNTHETIC-ALLOW": .used("synthetic-2", group: "SYNTHETIC-TEAM", expiresAt: late),
            "SYNTHETIC-BIN": .recycled(), "SYNTHETIC-HIDDEN-BIN": .recycled(.hidden),
        ])
        XCTAssertEqual(try vault.listCredentialGroups(), ["SYNTHETIC-EMPTY", "SYNTHETIC-TEAM"])
        let (id, credential) = try snapshot(library, "SYNTHETIC-ALLOW")
        XCTAssertEqual(credential.createdAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(credential.updatedAt, Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertNil(try record(library, Macs.id("SYNTHETIC-ALLOW")), "it belongs to no item until the new library has one")

        let binding = try XCTUnwrap(vault.syncBinding())
        XCTAssertEqual(binding.libraryID, library.libraryID.rawValue)
        XCTAssertEqual(binding.state, .joining)
        XCTAssertEqual(try binding.founder?.member().card.deviceID, try here(macs))
        XCTAssertEqual(binding.restored?.libraryID, macs.libraryID)
        XCTAssertEqual(binding.restored?.members, ["A", "B"])
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: library.libraryID), .on)
        XCTAssertTrue(try vault.agentAccessPolicyState().policy.readApprovalAuthentication)
        XCTAssertEqual(try count(library, .inbound), 0)

        // The 30 days in the Recycle Bin begin with the restore, not when they were recycled there.
        try vault.initializeSyncPermissions(libraryID: library.libraryID, allowRemote: true, bindings: [])
        func purge() throws -> Int { try vault.purgeExpiredRecycledCredentials(afterFetchUnder: library.fetchPermit).count }
        try advance(clock, library, by: 30 * day - 60)
        XCTAssertEqual(try purge(), 0)
        try advance(clock, library, by: 120)
        XCTAssertEqual(try purge(), 2)
    }

    /// Both sides come, beside each other, and nobody reads what one of them hides, or may have.
    func testWhatAnOpenConflictBecomes() async throws {
        typealias Side = (value: String?, permission: CredentialPermission)
        let cases: [(name: String, original: Side?, branch: Side, shown: [String: Shown])] = [
            ("BOTH", ("b", .ask), ("a", .allowed), ["": .used("b"), " (from A)": .used("a")]),
            ("HIDDEN-ORIGINAL", ("b", .hidden), ("a", .ask), ["": .used("b", .hidden), " (from A)": .used("a", .hidden)]),
            ("HIDDEN-BRANCH", ("b", .ask), ("a", .hidden), ["": .used("b", .hidden), " (from A)": .used("a", .hidden)]),
            ("DELETED", (nil, .ask), ("a", .ask), ["": .used("a")]),
            ("DELETED-HIDDEN", (nil, .ask), ("a", .hidden), ["": .used("a", .hidden)]),
            ("DELETION", ("b", .ask), (nil, .ask), ["": .used("b")]),
            ("DELETION-HIDDEN", ("b", .hidden), (nil, .ask), ["": .used("b", .hidden)]),
            ("MISSING", nil, ("a", .ask), ["": .used("a", .hidden)]),
        ]
        let (library, macs) = try await makeRestoring()
        var items: [SyncInboundItem] = [], expected: [String: Shown] = [:]
        for (short, original, side, shown) in cases {
            let name = "SYNTHETIC-" + short, id = Macs.id(name)
            func content(_ side: Side) throws -> Data? {
                try side.value.map { try Macs.credential(name, value: $0, permission: side.permission) }
            }
            if let original { items.append(try macs.item("B", id, ["B": 1], content: content(original))) }
            items.append(try branch(macs, "branch of " + name, of: id, ["A": 1], content(side)))
            for (suffix, credential) in shown { expected[name + suffix] = credential }
        }
        // Each of these was decided: the original's version knows the branch's, or the branch holds the cleanup.
        for name in ["SYNTHETIC-COVERED", "SYNTHETIC-CLEANED"] {
            items.append(try remote(macs, name, "b", counters: ["A": 1, "B": 2]))
            expected[name] = .used("b")
        }
        items.append(try branch(macs, "covered", of: Macs.id("SYNTHETIC-COVERED"), ["A": 1, "B": 1],
                                Macs.credential("SYNTHETIC-COVERED", value: "a")))
        items.append(try cleanup(macs, "cleaned", of: Macs.id("SYNTHETIC-CLEANED"), ["A": 3, "B": 1]))
        // Nobody else has this one's name, and it is the other side of a conflict all the same.
        items.append(try remote(macs, "SYNTHETIC-RENAMED", "b"))
        items.append(try branch(macs, "renamed", of: Macs.id("SYNTHETIC-RENAMED"), ["A": 1],
                                Macs.credential("SYNTHETIC-NEW-NAME", value: "a")))
        (expected["SYNTHETIC-RENAMED"], expected["SYNTHETIC-NEW-NAME (from A)"]) = (.used("b"), .used("a"))
        let preview = try restore(library, macs, items)
        XCTAssertEqual([preview.credentials, preview.openConflicts, preview.missing], [expected.count, cases.count + 1, 0])
        XCTAssertEqual(try shown(library), expected)
    }

    /// The originals first, each by the name of its record, and whoever can keep its own name does.
    func testNamesThatAreTaken() async throws {
        let studio = "Studio\u{200D} Mac"
        let (library, macs) = try await makeRestoring(adding: ["B", studio])
        let ids = ["first", "second", "third"].map(Macs.id).sorted { SyncRecordName.item($0).text < SyncRecordName.item($1).text }
        func named(_ name: String, _ id: SyncID, _ value: String, writer: String = "B") throws -> SyncInboundItem {
            try macs.item(writer, id, [writer: 1], content: Macs.credential(name, value: value))
        }
        let gone = Macs.id("deleted"), alsoGone = Macs.id("also deleted")
        let items = try [
            named("SYNTHETIC-TWICE", ids[2], "synthetic-3", writer: studio), named("synthetic-twice", ids[1], "synthetic-2"),
            named("SYNTHETIC-TWICE", ids[0], "synthetic-1"),
            // One has the name that another would get.
            named("SYNTHETIC-TWICE (from B)", Macs.id("other"), "synthetic-4"),
            macs.item("B", gone, ["B": 1], content: nil),
            branch(macs, "branch", of: gone, ["A": 1], Macs.credential("Synthetic-Twice", value: "synthetic-5")),
            // So has this one, which gets its name after all originals.
            macs.item("B", alsoGone, ["B": 1], content: nil),
            branch(macs, "another branch", of: alsoGone, ["A": 1], Macs.credential("SYNTHETIC-TWICE (from B 2)", value: "synthetic-6")),
        ]
        try restore(library, macs, items)
        XCTAssertEqual(try shown(library), [
            "SYNTHETIC-TWICE": .used("synthetic-1"), "SYNTHETIC-TWICE (from B)": .used("synthetic-4"),
            "synthetic-twice (from B 3)": .used("synthetic-2"), "SYNTHETIC-TWICE (from Studio Mac)": .used("synthetic-3"),
            "Synthetic-Twice (from A)": .used("synthetic-5"), "SYNTHETIC-TWICE (from B 2)": .used("synthetic-6"),
        ])
    }

    /// Two spellings are one group. With something missing, one that no credential here is in may be a Hidden credential's.
    func testGroups() async throws {
        let ids = ["one", "two"].map(Macs.id).sorted { SyncRecordName.item($0).text < SyncRecordName.item($1).text }
        for (unreadable, newer) in [([], []), ([Macs.id("gone")], []), ([], [Macs.id("gone")])] as [(Set<SyncID>, Set<SyncID>)] {
            let message = "missing \(unreadable.count), needs an update \(newer.count)", isComplete = unreadable.isEmpty && newer.isEmpty
            let (library, macs) = try await makeRestoring(), vault = library.vault
            let items = try [
                group(macs, "B", ids[1], ["B": 1], "Synthetic-Team"), group(macs, "B", ids[0], ["B": 1], "SYNTHETIC-TEAM"),
                group(macs, "B", Macs.id("empty"), ["B": 1], "SYNTHETIC-EMPTY"),
                remote(macs, "SYNTHETIC-ONE", "synthetic-1", group: "synthetic-team"),
                remote(macs, "SYNTHETIC-TWO", "synthetic-2", group: "SYNTHETIC-ALONE"),
            ]
            let preview = try restore(library, macs, items, unreadable: unreadable, newer: newer)
            XCTAssertEqual([preview.missing, preview.needsUpdate], [unreadable.count, newer.count], message)
            let groups = ["SYNTHETIC-ALONE"] + (isComplete ? ["SYNTHETIC-EMPTY"] : []) + ["SYNTHETIC-TEAM"]
            XCTAssertEqual(try vault.listCredentialGroups(), groups, message)
            XCTAssertEqual(try vault.brokerCredentialGroups(), groups, message)
            XCTAssertEqual(try shown(library)["SYNTHETIC-ONE"]?.group, "SYNTHETIC-TEAM", message)
            XCTAssertEqual(try vault.syncBinding()?.restored?.libraryID, isComplete ? macs.libraryID : nil,
                           "the old library has the only copy of the rest: \(message)")
        }
    }

    /// A damaged library, or an empty one, never takes the place of a good one.
    func testNothingToRestoreIsRefused() async throws {
        let (library, macs) = try await makeRestoring()
        let vault = library.vault
        try local(library, "SYNTHETIC-HERE", "synthetic-here")
        try vault.updateReadApprovalAuthentication(false, using: .allow)
        let inventory = try scan(library, macs, [macs.item("B", Macs.id("deleted"), ["B": 2], content: nil),
                                                 group(macs, "B", Macs.id("empty"), ["B": 1], "SYNTHETIC-EMPTY")])
        let preview = try vault.previewSyncRestore(inventory), before = try rows(library)
        XCTAssertEqual(preview.credentials, 0)
        XCTAssertThrowsError(try commit(library, macs, preview, inventory)) { XCTAssertEqual($0 as? SyncRestoreError, .nothingToRestore) }
        XCTAssertEqual(try rows(library), before)
        XCTAssertFalse(try vault.agentAccessPolicyState().policy.readApprovalAuthentication)
    }

    // MARK: What goes and what stays

    /// This Mac was a member once. What a lost Mac could read is still exposed, whoever wrote it, and the counter's mark in the
    /// Keychain outlives the library.
    func testWhatGoesAndWhatStays() async throws {
        let (library, former) = try await makeMember(adding: ["B", "Here"])
        let vault = library.vault
        let (item, id) = try remoteCredential(library, former, "SYNTHETIC-EXPOSED")
        try agentCommit(vault, .create(name: "SYNTHETIC-AGENT", value: "synthetic-agent"))
        _ = try send(library, former)
        try vault.saveSyncCounterMark(40)
        try vault.saveSyncWriterMark(SyncWriterMark(deviceID: try here(former), mark: 40))
        try await former.remove("B", by: "A")
        try vault.recordSyncExposures(try former.state.exposures)
        // Only its record here says what it is called now.
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-RENAMED", value: "synthetic-next"), using: .allow)
        let exposed = try vault.syncCredentialsToChange()
        XCTAssertTrue(exposed.flatMap(\.entries).contains { $0.itemID == item.version.itemID && $0.name == "SYNTHETIC-RENAMED" })
        try library.store.writeSyncTables {
            try $0.setState(.members, Data("synthetic".utf8))
            try $0.setState(.repairs, Data("synthetic".utf8))
            try $0.endBinding(.left)
        }
        let kept = ["credential_access_records", "agent_write_operations"], before = try rows(library)
        for table in kept { XCTAssertFalse(try XCTUnwrap(before[table]).isEmpty, table) }
        let counters = try vault.syncCounters(), mark = try vault.syncWriterMark()

        let macs = try Macs(libraryID: .random())
        try await macs.found("A", adding: ["B"])
        let inventory = try scan(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        try vault.commitSyncRestore(
            vault.previewSyncRestore(inventory), with: inventory, founding: .random(),
            as: .init(card: XCTUnwrap(former.identity("Here").frozenCard), headID: Macs.id("the new head"), displayName: "Here"),
            userRecordName: "synthetic-account", session: XCTUnwrap(vault.managementSessionID), under: macs.permit.accountPermit,
            renameSuffix: { "(from \($0) \($1))" })
        let after = try rows(library)
        for table in kept { XCTAssertEqual(after[table], before[table], table) }
        XCTAssertEqual(try shown(library), ["SYNTHETIC-THERE": .used("synthetic-there")])
        for table in SyncTable.allCases where ![.state, .exposures].contains(table) { XCTAssertEqual(try count(library, table), 0, table.rawValue) }
        XCTAssertEqual(try library.store.readSyncTables { tables in try SyncStateKey.allCases.filter { try tables.state($0) != nil } },
                       SyncStateKey.allCases.filter { [.binding, .counter, .members].contains($0) })
        XCTAssertEqual(try vault.syncCounters(), counters)
        XCTAssertEqual(try vault.syncWriterMark(), mark)
        let names = { (departures: SyncDecisionList<SyncDepartureExposure>) in departures.map { $0.entries.map(\.name).sorted() } }
        XCTAssertEqual(names(try vault.syncCredentialsToChange()), names(exposed))
        XCTAssertEqual(try vault.syncCredentialsToChange().map(\.admission), exposed.map(\.admission))
        XCTAssertEqual(try vault.syncCredentialsToChange().flatMap(\.entries).map(\.replacementSaved),
                       exposed.flatMap(\.entries).map(\.replacementSaved))
    }

    /// What agents have here: an approval that waits, a timed allowance, and a file that a running command reads.
    private struct Access {
        let pending: BrokerApprovalTicket
        let timed: String, file: String
        /// The file is there as long as this is.
        let lease: BrokerTextDeliveryLease
    }

    private func giveAgentsAccess(_ library: SyncPermissionLibrary) throws -> Access {
        let vault = library.vault
        let ask = try local(library, "SYNTHETIC-ASK", "synthetic-ask"), timed = try local(library, "SYNTHETIC-TIMED", "synthetic-timed")
        let pending = try library.pendingApproval(ask, "synthetic-ask"), ticket = try library.pendingApproval(timed, "synthetic-timed")
        _ = try vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .timedAllow(duration: 60))
        _ = try vault.createFileCredential(.init(
            name: "SYNTHETIC-FILE", snapshot: .init(originalFilename: "synthetic.txt", bytes: Data("synthetic".utf8)),
            environmentVariable: "FILE_PATH", permission: .allowed), using: .allow)
        guard case let .resolved(credentials, _, optionalLease) = try vault.brokerTextCredentials(
            for: .init(command: ["/usr/bin/true"], credentialNames: ["SYNTHETIC-FILE"]), cancellation: .init()),
            let lease = optionalLease, let file = credentials.first?.value else { throw SyntheticPolicyFailure() }
        try lease.performAuthorizedSpawn(afterAuthorization: {}, spawn: {})
        lease.finish()
        return Access(pending: pending, timed: timed, file: file, lease: lease)
    }

    private func assertAccess(_ access: Access, stands: Bool, _ library: SyncPermissionLibrary, _ message: String,
                              line: UInt = #line) throws {
        XCTAssertEqual(try library.status(access.pending), stands ? .pending : .cancelled, message, line: line)
        XCTAssertEqual(library.vault.approvalRequests.timedAllowanceDeadline(credentialID: access.timed) != nil, stands, message, line: line)
        XCTAssertEqual(FileManager.default.fileExists(atPath: access.file), stands, message, line: line)
    }

    /// Each trigger refuses one step's write, as a full disk would, and so does the Keychain. Agents keep what they have until
    /// the commit has gone through, and then nothing of it counts.
    func testAFailedStepLeavesEverythingAsItWas() async throws {
        let (library, former) = try await makeMember(adding: ["B", "Here"])
        let vault = library.vault, store = try library.store, keys = library.library.keys
        _ = try remoteCredential(library, former, "SYNTHETIC-FORMER")
        try store.writeSyncTables { try $0.endBinding(.left) }
        try vault.createCredentialGroup("SYNTHETIC-EMPTY", using: .allow)
        let access = try giveAgentsAccess(library)

        let macs = try Macs(libraryID: .random())
        try await macs.found("A", adding: ["B"])
        let items = try [remote(macs, "SYNTHETIC-ONE", "synthetic-1"), remote(macs, "SYNTHETIC-TWO", "synthetic-2"),
                         remote(macs, "SYNTHETIC-BIN", "synthetic-3", deletedAt: late)]
        let inventory = try scan(library, macs, items), preview = try vault.previewSyncRestore(inventory)
        let before = try rows(library), staged = try count(library, .inbound)
        let steps: [(step: String, trigger: String)] = [
            ("the credentials that go", #"DELETE ON "credentials""#), ("what sync kept", #"DELETE ON "sync_records""#),
            ("the binding that ended", #"DELETE ON "sync_state" WHEN OLD."key" = 'binding'"#),
            ("the first credential", #"INSERT ON "credentials""#),
            ("a later credential", #"INSERT ON "credentials" WHEN (SELECT COUNT(*) FROM "credentials") = 2"#),
            ("the Recycle Bin's days", #"INSERT ON "sync_recycle""#), ("the groups", #"INSERT ON "config""#),
            ("the stage", #"DELETE ON "sync_inbound""#), ("the founding", #"INSERT ON "sync_state" WHEN NEW."key" = 'binding'"#),
        ]
        let changes = CatalogChangeCounter()
        for (step, trigger) in steps {
            try await store.db.write { db in
                try db.execute(sql: "CREATE TEMP TRIGGER synthetic_failure BEFORE \(trigger) BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
            }
            XCTAssertThrowsError(try commit(library, macs, preview, inventory), step) {
                XCTAssertEqual(($0 as? DatabaseError)?.message, "synthetic", "\(step): \($0)")
            }
            try await store.db.write { try $0.execute(sql: "DROP TRIGGER synthetic_failure") }
            XCTAssertEqual(try rows(library), before, step)
            XCTAssertEqual(try count(library, .inbound), staged, step)
            try assertAccess(access, stands: true, library, step)
        }
        keys.deviceItemFailure = SyntheticPolicyFailure()
        XCTAssertThrowsError(try commit(library, macs, preview, inventory)) { XCTAssertTrue($0 is SyntheticPolicyFailure, "\($0)") }
        keys.deviceItemFailure = nil
        XCTAssertEqual(try rows(library), before, "Use Allow from other Macs")
        try assertAccess(access, stands: true, library, "Use Allow from other Macs")
        let tries = steps.count + 1
        XCTAssertEqual(changes.count, tries, "each has turned read authentication on, and nothing else")

        try commit(library, macs, preview, inventory)
        XCTAssertEqual(changes.count, tries + 2)
        XCTAssertEqual(try shown(library), ["SYNTHETIC-ONE": .used("synthetic-1"), "SYNTHETIC-TWO": .used("synthetic-2"),
                                            "SYNTHETIC-BIN": .recycled()])
        try assertAccess(access, stands: false, library, "restored")
        XCTAssertFalse(try vault.isAgentAccessPaused())
        let next = try library.pendingApproval(snapshot(library, "SYNTHETIC-ONE").id, "synthetic-next")
        XCTAssertEqual(try library.status(next), .pending, "agents ask again")
    }

    /// Read authentication is on before anything is replaced, so without it nothing is.
    func testReadAuthenticationComesFirst() async throws {
        let (library, macs) = try await makeRestoring()
        let vault = library.vault, keys = library.library.keys
        try local(library, "SYNTHETIC-HERE", "synthetic-here")
        try vault.updateReadApprovalAuthentication(false, using: .allow)
        let inventory = try scan(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        let preview = try vault.previewSyncRestore(inventory), before = try rows(library)
        keys.policySaveFailure = SyntheticPolicyFailure()
        XCTAssertThrowsError(try commit(library, macs, preview, inventory))
        keys.policySaveFailure = nil
        XCTAssertEqual(try rows(library), before)
        try await library.store.db.write { db in
            try db.execute(sql: "CREATE TEMP TRIGGER synthetic_failure BEFORE INSERT ON credentials BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
        }
        XCTAssertThrowsError(try commit(library, macs, preview, inventory))
        try await library.store.db.write { try $0.execute(sql: "DROP TRIGGER synthetic_failure") }
        XCTAssertEqual(try rows(library), before)
        XCTAssertTrue(try vault.agentAccessPolicyState().policy.readApprovalAuthentication, "it stays on")
        try commit(library, macs, preview, inventory)
        XCTAssertEqual(try shown(library), ["SYNTHETIC-THERE": .used("synthetic-there")])
    }

    func testPausedAccessStaysPaused() async throws {
        let (library, macs) = try await makeRestoring()
        let vault = library.vault
        try vault.pauseAgentAccess(using: .allow)
        try restore(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        XCTAssertTrue(try vault.isAgentAccessPaused())
        let id = try snapshot(library, "SYNTHETIC-THERE").id
        XCTAssertThrowsError(try library.pendingApproval(id, "synthetic-paused"))
        try vault.resumeAgentAccess(using: .allow)
        XCTAssertEqual(try library.status(library.pendingApproval(id, "synthetic-resumed")), .pending)
    }

    // MARK: What the person has not seen

    /// Whatever changed since the preview, here or there, and however little it moves the counts. Each side moves its own
    /// digest and not the other's.
    func testAChangeSinceThePreviewIsNotCommitted() async throws {
        enum Side { case here, there }
        typealias Change = (name: String, side: Side, isCounted: Bool,
                            make: (SyncPermissionLibrary, Macs, inout [SyncInboundItem]) async throws -> Void)
        let changes: [Change] = [
            ("another value here", .here, false, { library, _, _ in
                let id = try XCTUnwrap(library.vault.listTextCredentials().first).id
                _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-HERE", value: "synthetic-next"), using: .allow)
            }),
            ("another group here", .here, false, { library, _, _ in
                try library.vault.createCredentialGroup("SYNTHETIC-NEW", using: .allow)
            }),
            ("an agent's write here", .here, true, { [self] library, _, _ in
                try agentCommit(library.vault, .create(name: "SYNTHETIC-AGENT", value: "synthetic-agent"))
            }),
            ("another value there", .there, false, { [self] _, macs, items in
                items[0] = try remote(macs, "SYNTHETIC-THERE", "synthetic-next", counters: ["B": 2])
            }),
            ("another credential there", .there, true, { [self] _, macs, items in
                items.append(try remote(macs, "SYNTHETIC-NEW", "synthetic-new"))
            }),
            ("another Mac there", .there, false, { _, macs, _ in try await macs.add("C", by: "A") }),
        ]
        for (name, side, isCounted, make) in changes {
            let (library, macs) = try await makeRestoring(), vault = library.vault
            try local(library, "SYNTHETIC-HERE", "synthetic-here")
            var items = try [remote(macs, "SYNTHETIC-THERE", "synthetic-there")]
            let preview = try vault.previewSyncRestore(scan(library, macs, items))
            try await make(library, macs, &items)
            let inventory = try scan(library, macs, items), before = try rows(library)
            XCTAssertThrowsError(try commit(library, macs, preview, inventory), name) { XCTAssertEqual($0 as? SyncMergeError, .changed, name) }
            XCTAssertEqual(try rows(library), before, name)
            let next = try vault.previewSyncRestore(inventory)
            XCTAssertEqual(next.digests.local == preview.digests.local, side == .there, name)
            XCTAssertEqual(next.digests.remote == preview.digests.remote, side == .here, name)
            XCTAssertEqual([next.credentialsHere, next.credentials] == [preview.credentialsHere, preview.credentials], !isCounted, name)
            XCTAssertFalse(next.isSame(as: preview), name)
            XCTAssertTrue(try vault.previewSyncRestore(inventory).isSame(as: next), name)
            try commit(library, macs, next, inventory)
            XCTAssertNil(try shown(library)["SYNTHETIC-HERE"], name)
        }
    }

    /// What stood when the commit began is checked again in its transaction.
    func testAChangeJustBeforeTheTransactionIsNotCommittedOver() async throws {
        let changes: [(name: String, make: (SyncPermissionLibrary, Macs) throws -> Void, isExpected: (Error) -> Bool)] = [
            ("a library begins", { library, _ in
                _ = try library.vault.beginSyncBinding(libraryID: .random(), userRecordName: "synthetic-account")
            }, { $0 as? SyncRestoreError == .inLibrary }),
            ("the session closes", { library, _ in library.vault.endManagementSession() }, { $0 is VaultError }),
            ("a credential goes", { library, _ in try library.store.db.write { try $0.execute(sql: "DELETE FROM credentials") } },
             { $0 as? SyncMergeError == .changed }),
            ("the stage is another one", { library, _ in try library.store.db.write { try $0.execute(sql: "DELETE FROM sync_inbound") } },
             { $0 as? SyncMergeError == .changed }),
        ]
        for (name, make, isExpected) in changes {
            let (library, macs) = try await makeRestoring()
            try local(library, "SYNTHETIC-HERE", "synthetic-here")
            let inventory = try scan(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
            let preview = try library.vault.previewSyncRestore(inventory)
            // A permit asks whether its storage stands when it is made, and again once the exclusive change has begun.
            nonisolated(unsafe) var change: (() throws -> Void)?
            let send = try macs.access.permit(verifyStorage: {
                try change?()
                change = nil
                return true
            })
            change = { try make(library, macs) }
            XCTAssertThrowsError(try commit(library, macs, preview, inventory, under: .init(send, userRecordName: "synthetic-account")), name) {
                XCTAssertTrue(isExpected($0), "\(name): \($0)")
            }
            XCTAssertNil(try library.vault.syncBinding()?.founder, name)
            if name == "the session closes" { try library.vault.beginManagementSession(using: .allow) }
            XCTAssertNil(try shown(library)["SYNTHETIC-THERE"], name)
        }
    }

    /// The consent belongs to one management session and one account.
    func testAnotherSessionOrAnotherAccountIsRefused() async throws {
        let (library, macs) = try await makeRestoring()
        let vault = library.vault, session = try XCTUnwrap(vault.managementSessionID)
        try local(library, "SYNTHETIC-HERE", "synthetic-here")
        try vault.updateReadApprovalAuthentication(false, using: .allow)
        let inventory = try scan(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        let preview = try vault.previewSyncRestore(inventory), before = try rows(library)
        vault.endManagementSession()
        try vault.beginManagementSession(using: .allow)
        XCTAssertThrowsError(try commit(library, macs, preview, inventory, session: session)) { XCTAssertTrue($0 is VaultError) }
        XCTAssertFalse(try vault.agentAccessPolicyState().policy.readApprovalAuthentication, "nothing has begun")
        let other = SyncAccountPermit(try macs.access.permit(), userRecordName: "synthetic-other")
        XCTAssertThrowsError(try commit(library, macs, preview, inventory, under: other)) {
            XCTAssertEqual($0 as? SyncTransportError, .stalePermit)
        }
        XCTAssertEqual(try rows(library), before)
    }

    /// Reading for a preview ends with its task. A swap that has begun does not.
    func testACancelledTaskDoesNotEndTheSwap() async throws {
        let (library, macs) = try await makeRestoring()
        try local(library, "SYNTHETIC-HERE", "synthetic-here")
        let inventory = try scan(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        let preview = try library.vault.previewSyncRestore(inventory)
        withUnsafeCurrentTask { $0?.cancel() }
        XCTAssertThrowsError(try library.vault.previewSyncRestore(inventory)) { XCTAssertTrue($0 is CancellationError) }
        try commit(library, macs, preview, inventory)
        XCTAssertEqual(try shown(library), ["SYNTHETIC-THERE": .used("synthetic-there")])
    }

    // MARK: The old library

    /// It is offered until the person has decided, and never again after that.
    func testTheOfferOfTheOldLibraryEnds() async throws {
        let (library, macs) = try await makeRestoring()
        let vault = library.vault
        try restore(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        try vault.initializeSyncPermissions(libraryID: library.libraryID, allowRemote: true, bindings: [])
        XCTAssertEqual(try vault.syncBinding()?.restored?.libraryID, macs.libraryID, "becoming a member keeps it")
        try vault.endSyncRestoredLibraryOffer(library.libraryID)
        XCTAssertNotNil(try vault.syncBinding()?.restored, "another library")
        let binding = try vault.syncBinding()
        try vault.endSyncRestoredLibraryOffer(macs.libraryID)
        XCTAssertNil(try vault.syncBinding()?.restored)
        XCTAssertEqual(try vault.syncBinding()?.id, binding?.id)
        XCTAssertEqual(try vault.syncBinding()?.isMember, true)
    }

    func testTheOfferOfTheOldLibraryEndsWithTheMembership() async throws {
        let (library, macs) = try await makeRestoring()
        try restore(library, macs, [remote(macs, "SYNTHETIC-THERE", "synthetic-there")])
        try library.store.writeSyncTables { try $0.endBinding(.left) }
        XCTAssertNil(try library.vault.syncBinding()?.restored)
    }
}
