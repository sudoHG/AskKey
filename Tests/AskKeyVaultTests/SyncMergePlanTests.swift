import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What a merge would do (credential-sync spec → Joining and the merge plan → Plan rules). Synthetic values only.
final class SyncMergePlanTests: SyncMergeTestCase {
    private typealias Rename = SyncMergePlan.Rename

    func testEveryCredentialEndsInOneWay() async throws {
        let (library, macs) = try await makeJoining()
        try local(library, "SYNTHETIC-SAME", "synthetic-same")
        try local(library, "SYNTHETIC-HERE", "synthetic-here")
        // Another one of the library has the name, and an identical one the first or the second candidate.
        try local(library, "SYNTHETIC-FIRST", "synthetic-first")
        try local(library, "SYNTHETIC-SECOND", "synthetic-second")
        try local(library, "SYNTHETIC-DIFFERENT", "synthetic-here")
        try local(library, "SYNTHETIC-BIN", "synthetic-bin", recycled: true)
        try local(library, "SYNTHETIC-BIN-FIRST", "synthetic-bin", recycled: true)
        try local(library, "SYNTHETIC-BIN-HERE", "synthetic-here", recycled: true)
        try local(library, "SYNTHETIC-BIN-DIFFERENT", "synthetic-here", recycled: true)
        let items = try [
            remote(macs, "SYNTHETIC-SAME", "synthetic-same"),
            remote(macs, "SYNTHETIC-THERE", "synthetic-there"),
            remote(macs, "SYNTHETIC-FIRST", "synthetic-b"), remote(macs, "SYNTHETIC-FIRST (Here)", "synthetic-first"),
            remote(macs, "SYNTHETIC-SECOND", "synthetic-b"), remote(macs, "SYNTHETIC-SECOND (Here)", "synthetic-b"),
            remote(macs, "SYNTHETIC-SECOND (Here 2)", "synthetic-second"),
            remote(macs, "SYNTHETIC-DIFFERENT", "synthetic-b"),
            remote(macs, "SYNTHETIC-BIN", "synthetic-bin"),
            remote(macs, "SYNTHETIC-BIN-FIRST", "synthetic-b"), remote(macs, "SYNTHETIC-BIN-FIRST (Here)", "synthetic-bin"),
            remote(macs, "SYNTHETIC-BIN-DIFFERENT", "synthetic-b"),
        ]
        let before = try storedRows(library), plan = try plan(library, macs, items)
        XCTAssertEqual(plan.same, 5)
        XCTAssertEqual(plan.addedHere, items.count - 5)
        XCTAssertEqual(plan.joining, 4)
        XCTAssertEqual(plan.renamed, [
            Rename(from: "SYNTHETIC-DIFFERENT", to: "SYNTHETIC-DIFFERENT (Here)"),
            Rename(from: "SYNTHETIC-FIRST", to: "SYNTHETIC-FIRST (Here)"),
            Rename(from: "SYNTHETIC-SECOND", to: "SYNTHETIC-SECOND (Here 2)"),
            Rename(from: "SYNTHETIC-BIN-DIFFERENT", to: "SYNTHETIC-BIN-DIFFERENT (Here)"),
        ])
        XCTAssertEqual(plan.restoredHere, ["SYNTHETIC-BIN", "SYNTHETIC-BIN-FIRST (Here)"])
        XCTAssertEqual(plan.recycledHere, [])
        XCTAssertEqual(plan.differing, [])
        XCTAssertEqual(plan.notSynced, [])
        XCTAssertEqual([plan.openConflicts, plan.removedMacChanges, plan.newerRecords, plan.decisionsEnding], [0, 0, 0, 0])

        // It stores its digests and nothing else.
        var after = try storedRows(library)
        XCTAssertNotEqual(after["sync_state"], before["sync_state"])
        after["sync_state"] = before["sync_state"]
        XCTAssertEqual(after, before)
        XCTAssertEqual(try library.vault.syncMergeDigests(), plan.digests)
    }

    /// Names are compared without case, a library credential takes one local one, and a name that a version waiting for a
    /// decision has is taken as well.
    func testNames() async throws {
        let (library, macs) = try await makeJoining(adding: ["B", "C", "Here"])
        try local(library, "SYNTHETIC-CASE", "synthetic-case")
        try local(library, "SYNTHETIC-HELD", "synthetic-here")
        try local(library, "SYNTHETIC-HELD-SAME", "synthetic-held")
        try local(library, "SYNTHETIC-HELD-HERE", "synthetic-here")
        try local(library, "SYNTHETIC-FREE", "synthetic-here")
        try local(library, "SYNTHETIC-ONCE", "synthetic-once")
        try local(library, "SYNTHETIC-ONCE (HERE)", "synthetic-once")
        try local(library, "SYNTHETIC-TAKEN", "synthetic-here")
        try local(library, "SYNTHETIC-TAKEN (Here)", "synthetic-other")
        let items = try [
            remote(macs, "Synthetic-Case", "synthetic-case"),
            remote(macs, "SYNTHETIC-HELD", "synthetic-c", writer: "C"),
            remote(macs, "SYNTHETIC-HELD-SAME", "synthetic-held", writer: "C"),
            // Only a different one of the library's under the own name leads to a candidate's.
            remote(macs, "SYNTHETIC-HELD-HERE", "synthetic-c", writer: "C"), remote(macs, "SYNTHETIC-HELD-HERE (Here)", "synthetic-here"),
            // It is in no use as a name, because nothing here is called so.
            remote(macs, "SYNTHETIC-FREE (Here)", "synthetic-b"),
            remote(macs, "SYNTHETIC-ONCE", "synthetic-b"),
            remote(macs, "SYNTHETIC-ONCE (Here)", "synthetic-once"),
            remote(macs, "SYNTHETIC-TAKEN", "synthetic-b"), remote(macs, "SYNTHETIC-TAKEN (Here 2)", "synthetic-c", writer: "C"),
        ]
        try await macs.remove("C", by: "A")
        let plan = try plan(library, macs, items)
        XCTAssertEqual(plan.renamed, [
            Rename(from: "SYNTHETIC-HELD", to: "SYNTHETIC-HELD (Here)"),
            Rename(from: "SYNTHETIC-HELD-HERE", to: "SYNTHETIC-HELD-HERE (Here 2)"),
            Rename(from: "SYNTHETIC-HELD-SAME", to: "SYNTHETIC-HELD-SAME (Here)"),
            Rename(from: "SYNTHETIC-ONCE", to: "SYNTHETIC-ONCE (Here 2)"),
            Rename(from: "SYNTHETIC-TAKEN", to: "SYNTHETIC-TAKEN (Here 3)"),
        ], "another spelling is the library's, without a word")
        XCTAssertEqual([plan.same, plan.joining, plan.addedHere, plan.removedMacChanges], [2, 7, 4, 4])
    }

    /// Two long names have the same candidate once they are shortened. It goes to one of them.
    func testACandidateIsGivenOnce() async throws {
        let (library, macs) = try await makeJoining()
        let start = "SYNTHETIC-X" + String(repeating: "X", count: CredentialName.maximumLength - 12), names = [start + "A", start + "B"]
        for name in names { try local(library, name, "synthetic-here") }
        let renamed = try merge(library, macs, names.map { try remote(macs, $0, "synthetic-b") }).renamed
        XCTAssertEqual(renamed.map(\.from), names)
        XCTAssertEqual(renamed.map { String($0.to.drop { $0 == "X" || "SYNTHETIC-".contains($0) }) }, [" (Here)", " (Here 2)"])
        XCTAssertEqual(try shown(library).count, 4)
    }

    func testThisMacsNameInACandidate() async throws {
        let (library, macs) = try await makeJoining()
        try local(library, "SYNTHETIC-TAKEN", "synthetic-here")
        let long = "SYNTHETIC-X" + String(repeating: "X", count: CredentialName.maximumLength - 11)
        try local(library, long, "synthetic-here")
        let items = try [remote(macs, "SYNTHETIC-TAKEN", "synthetic-b"), remote(macs, long, "synthetic-b")]
        func renamed(_ mac: String, _ name: String = "SYNTHETIC-TAKEN") throws -> String? {
            try plan(library, macs, items, ownName: DeviceDisplayName.clean(mac)).renamed.first { $0.from == name }?.to
        }
        XCTAssertEqual(try renamed("Studio"), "SYNTHETIC-TAKEN (Studio)")
        XCTAssertEqual(try renamed("Studio\u{200D} Mac"), "SYNTHETIC-TAKEN (Studio Mac)")
        XCTAssertEqual(try renamed("Mac 🖥️"), "SYNTHETIC-TAKEN (Mac 🖥️)")
        XCTAssertEqual(try renamed("👩\u{200D}💻"), "SYNTHETIC-TAKEN (👩💻)", "without the joiner")
        XCTAssertEqual(try renamed("  \u{200B}\n "), "SYNTHETIC-TAKEN (Mac)")
        XCTAssertEqual(try renamed(""), "SYNTHETIC-TAKEN (Mac)")
        let shortened = try XCTUnwrap(try renamed(String(repeating: "\u{9577}", count: 400), long))
        XCTAssertEqual(shortened.count, CredentialName.maximumLength)
        XCTAssertTrue(shortened.hasPrefix("SYNTHETIC-X") && shortened.hasSuffix(" (" + String(repeating: "\u{9577}", count: 64) + ")"),
                      shortened)
    }

    func testWhatCannotBeSentIsSaid() async throws {
        let (library, macs) = try await makeJoining()
        let denied = try local(library, "SYNTHETIC-DENIED", "synthetic-denied")
        var row = try XCTUnwrap(try library.store.fetchCredential(id: denied))
        row.encryptedEnvironmentVariable = try VaultCrypto.encrypt("PATH", using: library.library.key)
        row.encryptedComponentMetadata = try CredentialComponentMetadata(singleKind: .text, mapping: "PATH")
            .encrypted(using: library.library.key)
        try library.store.updateCredential(row)
        let historical = try local(library, "SYNTHETIC-HISTORICAL", "synthetic")
        row = try XCTUnwrap(try library.store.fetchCredential(id: historical))
        row.encryptedPayload = try VaultCrypto.encrypt(String(repeating: "X", count: 5 * 1024 * 1024 + 1), using: library.library.key)
        try library.store.updateCredential(row)
        let large = try library.vault.createTextCredential(.init(
            name: "SYNTHETIC-LARGE", value: "synthetic",
            privateNotes: String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)), using: .allow).id
        let items = try [remote(macs, "SYNTHETIC-DENIED", "synthetic-b")]

        let plan = try merge(library, macs, items)
        XCTAssertEqual(plan.notSynced, [
            .init(name: "SYNTHETIC-DENIED (Here)", reason: .invalid, deniedMapping: "PATH"),
            .init(name: "SYNTHETIC-HISTORICAL", reason: .invalid, deniedMapping: nil),
            .init(name: "SYNTHETIC-LARGE", reason: .tooLarge, deniedMapping: nil),
        ])
        XCTAssertEqual(try library.vault.syncOutboundStatus(writer: here(macs)).notSynced,
                       [denied: .invalid, historical: .invalid, large: .tooLarge], "as after the commit")
        XCTAssertEqual(try intents(library).count, 3, "they wait")
    }

    /// What the library has not decided, or this reader cannot read, is counted and stays staged.
    func testTheLibrarysOpenDecisionsAreCounted() async throws {
        let (library, macs) = try await makeJoining(adding: ["B", "C", "D", "Here"])
        let original = Macs.id("SYNTHETIC-CONFLICT"), newer = Macs.id("SYNTHETIC-NEWER")
        let theirs = try Macs.credential("SYNTHETIC-CONFLICT", value: "synthetic-a")
        let items = try [
            remote(macs, "SYNTHETIC-CONFLICT", "synthetic-b", counters: ["A": 1, "B": 2]),
            branch(macs, "open", of: original, ["A": 2, "B": 1], theirs),
            branch(macs, "covered", of: original, ["A": 1, "B": 1], theirs),
            macs.item("B", newer, ["B": 3], content: Data("synthetic".utf8), contentFormat: 9),
            branch(macs, "of a newer one", of: newer, ["A": 3], theirs),
            remote(macs, "SYNTHETIC-REMOVED", "synthetic-c", writer: "C"),
            remote(macs, "SYNTHETIC-LEAVER", "synthetic-d", writer: "D"),
        ]
        try await macs.remove("C", by: "A")
        try await macs.leave("D")
        let plan = try library.vault.planSyncMerge(scan(library, macs, items, newerRecords: 2))
        XCTAssertEqual(plan.openConflicts, 1)
        XCTAssertEqual(plan.removedMacChanges, 2, "the removed one's, and the leaver's, whose final head is still to come")
        XCTAssertEqual(plan.newerRecords, 3)
        XCTAssertEqual(plan.addedHere, 1)
        XCTAssertEqual(plan.arrivals.map(\.item), [original] + [Macs.id("covered"), Macs.id("open")].sorted {
            SyncRecordName.item($0).text < SyncRecordName.item($1).text
        })
    }

    /// Identical is what ADR 0012 compares, and text to the byte.
    func testWhatCountsAsIdentical() async throws {
        let (library, macs) = try await makeJoining()
        let composed = "synthetic-\u{E9}", decomposed = "synthetic-e\u{301}"
        XCTAssertEqual(composed, decomposed)
        try local(library, "SYNTHETIC-BYTES", decomposed)
        try local(library, "SYNTHETIC-NAME-\u{E9}", "synthetic-name")
        try local(library, "SYNTHETIC-SETTINGS", "synthetic-settings", .allowed, group: "SYNTHETIC-HERE",
                  expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        _ = try library.vault.createTextCredential(.init(name: "SYNTHETIC-NOTES", value: "synthetic-notes",
                                                         privateNotes: "synthetic"), using: .allow)
        let plan = try plan(library, macs, [
            remote(macs, "SYNTHETIC-BYTES", composed), remote(macs, "SYNTHETIC-NAME-e\u{301}", "synthetic-name"),
            remote(macs, "SYNTHETIC-SETTINGS", "synthetic-settings", .hidden),
            remote(macs, "SYNTHETIC-NOTES", "synthetic-notes"),
        ])
        XCTAssertEqual(plan.renamed.map(\.from), ["SYNTHETIC-BYTES", "SYNTHETIC-NOTES"])
        XCTAssertEqual(plan.differing, [.init(name: "SYNTHETIC-SETTINGS", settings: [
            .permission(here: .allowed, library: .hidden), .expiry(Date(timeIntervalSince1970: 4_000_000_000)), .group(nil),
        ])])
        XCTAssertEqual([plan.same, plan.joining, plan.addedHere], [2, 2, 2])
    }

    /// A file counts with its name, and every field with its value and its mapping.
    func testWhatCountsAsIdenticalInFilesAndFields() async throws {
        typealias Field = CredentialComponentInput
        let (library, macs) = try await makeJoining(), vault = library.vault, bytes = Data([0, 1, 2, 0xff])
        let fields: [Field] = [
            Field(name: "USER", value: .text("synthetic-user"), delivery: .environmentVariable("SYNTHETIC_USER")),
            Field(name: "KEY", value: .file(filename: "synthetic.pem", bytes: bytes), delivery: .temporaryFile("SYNTHETIC_KEY")),
        ]
        let changes: [(name: String, isFile: Bool, change: (inout [Field]) -> Void)] = [
            ("SYNTHETIC-FILE", true, { _ in }),
            ("SYNTHETIC-FILE-NAME", true, { $0[0].value = .file(filename: "other.pem", bytes: bytes) }),
            ("SYNTHETIC-FILE-BYTE", true, { $0[0].value = .file(filename: "synthetic.pem", bytes: Data([0, 1, 3, 0xff])) }),
            ("SYNTHETIC-FIELDS", false, { _ in }),
            ("SYNTHETIC-FIELDS-VALUE", false, { $0[0].value = .text("synthetic-other") }),
            ("SYNTHETIC-FIELDS-MAPPING", false, { $0[1].delivery = .temporaryFile("SYNTHETIC_OTHER") }),
            ("SYNTHETIC-FIELDS-UNMAPPED", false, { $0[0].delivery = .none }),
            ("SYNTHETIC-FIELDS-MORE", false, { $0.append(Field(name: "MORE", value: .text("synthetic"), delivery: .none)) }),
        ]
        let items = try changes.map { name, isFile, change -> SyncInboundItem in
            let id = try isFile
                ? vault.createFileCredential(.init(name: name, snapshot: .init(originalFilename: "synthetic.pem", bytes: bytes)), using: .allow).id
                : vault.createBundleCredential(.init(name: name, components: fields), using: .allow).id
            var object = try XCTUnwrap(library.store.fetchCredential(id: id)).snapshotCredential(key: library.library.key)
            change(&object.components)
            return try macs.item("B", Macs.id(name), ["B": 1], content: SyncObjectCoding.encode(object))
        }
        let plan = try plan(library, macs, items)
        let same = ["SYNTHETIC-FILE", "SYNTHETIC-FIELDS"]
        XCTAssertEqual(plan.renamed.map(\.from).sorted(), changes.map(\.name).filter { !same.contains($0) }.sorted())
        XCTAssertEqual([plan.same, plan.joining, plan.addedHere, plan.differing.count], [2, 6, 6, 0])
    }

    func testAPlanShowsNoNameAndNoValue() async throws {
        let (library, macs) = try await makeJoining()
        try local(library, "SYNTHETIC-TAKEN", "synthetic-secret-here")
        try local(library, "SYNTHETIC-SAME", "synthetic-secret", group: "SYNTHETIC-HERE")
        let plan = try plan(library, macs, [remote(macs, "SYNTHETIC-TAKEN", "synthetic-secret-b"),
                                            remote(macs, "SYNTHETIC-SAME", "synthetic-secret", group: "SYNTHETIC-THERE")])
        var dumped = ""
        dump(plan, to: &dumped)
        for text in ["\(plan)", String(reflecting: plan), dumped] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("synthetic"), text)
        }
        XCTAssertEqual("\(plan)", "SyncMergePlan(addedHere: 1, joining: 1, same: 1, renamed: 1, differing: 1, recycledHere: 0, "
            + "restoredHere: 0, notSynced: 0)")
    }

    /// Only a binding that waits to merge has a plan.
    func testOnlyAWaitingBindingHasAPlan() async throws {
        let (library, macs) = try await makeJoining()
        let inventory = try scan(library, macs, [])
        try library.store.writeSyncTables { try $0.endBinding(.left) }
        XCTAssertThrowsError(try library.vault.planSyncMerge(inventory)) { XCTAssertEqual($0 as? SyncMergeError, .refused) }
        // Another binding, without this Mac's Add.
        _ = try library.vault.beginSyncBinding(libraryID: macs.libraryID, userRecordName: "synthetic-account", enrollment: enrollment(macs))
        XCTAssertThrowsError(try library.vault.planSyncMerge(inventory)) { XCTAssertEqual($0 as? SyncMergeError, .refused) }
        XCTAssertThrowsError(try library.vault.planSyncMerge(scan(library, macs, []))) {
            XCTAssertEqual($0 as? SyncMergeError, .refused)
        }
        XCTAssertNil(try library.vault.syncMergeDigests())
    }

    /// Nor has one whose join the person has cancelled, and the plan before that is gone with it, until the wait goes on.
    func testACancelledJoinHasNoPlan() async throws {
        let (library, macs) = try await makeJoining(), vault = library.vault
        let inventory = try scan(library, macs, []), plan = try vault.planSyncMerge(inventory)
        XCTAssertEqual(try vault.syncMergeDigests(), plan.digests)
        try cancel(library)
        XCTAssertNil(try vault.syncMergeDigests())
        XCTAssertThrowsError(try vault.planSyncMerge(inventory)) { XCTAssertEqual($0 as? SyncMergeError, .refused) }
        XCTAssertNil(try vault.syncMergeDigests())
        let join = try XCTUnwrap(vault.unfinishedSyncJoin())
        try vault.updateSyncEnrollment(join.enrollment.transcript, from: join.enrollment.state, to: .pendingMerge)
        XCTAssertNil(try vault.syncMergeDigests())
        XCTAssertEqual(try vault.planSyncMerge(inventory), plan)
        // Without an enrollment nobody waits for a merge.
        try library.store.writeSyncTables { try $0.deleteState(.enrollment) }
        XCTAssertThrowsError(try vault.planSyncMerge(inventory)) { XCTAssertEqual($0 as? SyncMergeError, .refused) }
    }

    /// However a join ends, its plan goes with what it read of the library.
    func testAPlanEndsWithItsJoin() async throws {
        for (name, end) in [("the library is gone", true), ("this Mac has left", false)] {
            let (library, macs) = try await makeJoining(), vault = library.vault
            _ = try plan(library, macs, [])
            if end {
                try cancel(library)
                let join = try XCTUnwrap(vault.unfinishedSyncJoin())
                // As a plan that was still being made when the person cancelled would leave them.
                try library.store.writeSyncTables { try $0.setState(.pendingPlan, Data([1])) }
                try vault.endSyncEnrollment(join.enrollment.transcript, from: join.enrollment.state, libraryIsGone: true)
            } else {
                let binding = try XCTUnwrap(vault.syncBinding())
                try library.store.writeSyncTables { try $0.endJoin(binding, as: .left) }
            }
            XCTAssertNil(try library.store.readSyncTables { try $0.state(.pendingPlan) }, name)
        }
    }

    /// A row without its tag fails as any other read of it does.
    func testARowWithoutItsTagHasNoPlan() async throws {
        let (library, macs) = try await makeJoining()
        try local(library, "SYNTHETIC-HERE", "synthetic-here")
        try await library.store.db.write { try $0.execute(sql: "UPDATE credentials SET authentication_tag = NULL") }
        XCTAssertThrowsError(try plan(library, macs, [])) {
            XCTAssertEqual($0 as? CredentialRecordAuthenticationError, .missingAuthentication)
        }
    }
}
