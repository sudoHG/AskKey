import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What the person sees before a decision (credential-sync spec → Conflicts, collisions and holds): both sides, what differs,
/// and what the credential and the other Mac are called. That a Discard publishes the side shown is in
/// `SyncDecisionSidesTests+Discard.swift`, what makes a decision an old one in `SyncDecisionSidesTests+Changed.swift`, and what
/// no longer waits without a library in `SyncDecisionSidesTests+Alone.swift`.
/// Synthetic values only.
final class SyncDecisionSidesTests: SyncDecisionTestCase {
    private static let file = CredentialComponentValue.file(filename: "synthetic.txt", bytes: Data("synthetic-bytes".utf8))

    /// USER as a text and KEY as a file.
    private static func several(_ credential: inout BackupSnapshot.Credential) {
        credential.payloadKind = .bundle
        credential.components = [
            CredentialComponentInput(name: "USER", value: .text("synthetic-user"), delivery: .environmentVariable("SYNTHETIC_USER")),
            CredentialComponentInput(name: "KEY", value: file, delivery: .temporaryFile("SYNTHETIC_KEY"))
        ]
    }

    // MARK: What differs

    func testEachDifferenceIsNamed() async throws {
        let (library, macs) = try await makeMember()
        func several(_ change: @escaping Change) -> Change { { Self.several(&$0); change(&$0) } }
        let cases: [(label: String, mine: Change, theirs: Change, expected: [SyncDifference])] = [
            ("nothing", { _ in }, { _ in }, []),
            ("name", { _ in }, { $0.name = "SYNTHETIC-RENAMED" }, [.name]),
            ("group", { _ in }, { $0.groupName = "SYNTHETIC-TEAM" }, [.group]),
            ("permission", { _ in }, { $0.permission = .allowed }, [.permission]),
            ("expiry", { _ in }, { $0.expiresAt = Date(timeIntervalSince1970: 2_000_000_000) }, [.expiry]),
            ("bin", { _ in }, { $0.deletedAt = Date(timeIntervalSince1970: 1_800_000_200) }, [.isRecycled]),
            ("instructions", { _ in }, { $0.usageInstructions = "synthetic instructions" }, [.usageInstructions]),
            ("notes", { _ in }, { $0.privateNotes = "synthetic-note" }, [.privateNotes]),
            ("mapping", { _ in }, { $0.components = [.init(name: "TOKEN", value: .text("synthetic-value"), delivery: .environmentVariable("TOKEN"))] },
             [.mapping(component: nil)]),
            ("value", { _ in }, { $0.components[0].value = .text("synthetic-other") }, [.content(component: nil)]),
            ("file", { _ in }, {
                ($0.payloadKind, $0.components) = (.file, [.init(name: "FILE", value: Self.file, delivery: .none)])
            }, [.payloadKind, .content(component: nil)]),
            ("several", { _ in }, several { _ in }, [.payloadKind, .component(nil), .component("USER"), .component("KEY")]),
            ("one value", several { _ in }, several { $0.components[0].value = .text("synthetic-other") }, [.content(component: "USER")]),
            ("file name", several { _ in }, several {
                $0.components[1].value = .file(filename: "other.txt", bytes: Data("synthetic-bytes".utf8))
            }, [.content(component: "KEY")]),
            ("masking", several { _ in }, several { $0.components[0].masked = false }, [.content(component: "USER")]),
            ("one mapping", several { _ in }, several { $0.components[1].delivery = .none }, [.mapping(component: "KEY")]),
            ("only here", several { _ in }, several { $0.components.removeLast() }, [.component("KEY")]),
            ("only there", several { $0.components.removeFirst() }, several { _ in }, [.component("USER")]),
            ("two at once", { _ in }, { ($0.privateNotes, $0.components[0].value) = ("synthetic-note", .text("synthetic-other")) },
             [.privateNotes, .content(component: nil)])
        ]
        for (label, mine, theirs, expected) in cases {
            let conflict = try branchConflict(library, macs, "SYNTHETIC-\(label)", mine: mine, theirs: theirs)
            XCTAssertEqual(try library.vault.syncSides(of: conflict).differences, expected, label)
            XCTAssertEqual(try library.vault.revealSyncSides(of: conflict, using: .allow).differences, expected, label)
        }
    }

    /// A read without authentication says no more of a side than the credential's page does before a reveal, and one
    /// authentication reveals both.
    func testASideIsWhatTheCredentialsPageShows() async throws {
        let kinds: [(String, Change)] = [
            ("text", { _ in }), ("file", { ($0.payloadKind, $0.components) = (.file, [.init(name: "FILE", value: Self.file, delivery: .none)]) }),
            ("several", { Self.several(&$0); $0.components[0].masked = false })
        ]
        for (kind, shape) in kinds {
            let (library, macs) = try await makeMember()
            func side(_ credential: inout BackupSnapshot.Credential) {
                shape(&credential)
                (credential.privateNotes, credential.usageInstructions) = ("synthetic-note", "synthetic instructions")
            }
            let shown = try branchConflict(library, macs, "SYNTHETIC-\(kind)", mine: side, theirs: side)
            let id = try XCTUnwrap(shown.credentialID)
            let sides = try library.vault.syncSides(of: shown)
            let listed = try XCTUnwrap(try library.vault.listTextCredentials().first { $0.id == id })
            XCTAssertEqual(sides.thisMac, comparable(listed), kind)
            for side in [sides.thisMac, sides.other] {
                let side = try XCTUnwrap(side)
                XCTAssertNil(side.value ?? side.originalFilename ?? side.privateNotes, kind)
                XCTAssertNil(side.fileBytes, kind)
                XCTAssertTrue(side.components.allSatisfy { $0.value == nil && $0.masked }, kind)
            }
            XCTAssertEqual(sides.differences, [], kind)

            XCTAssertThrowsError(try library.vault.revealSyncSides(of: shown, using: .deny))
            let reasons = AuthenticationReasons()
            let revealed = try library.vault.revealSyncSides(of: shown, using: ManagementAuthenticator { reasons.append($0); return true })
            XCTAssertEqual(reasons.values, [CredentialManagementCopy.revealReason], kind)
            XCTAssertEqual(revealed.thisMac, comparable(try library.vault.revealTextCredential(id: id, using: .allow)), kind)
            XCTAssertEqual(revealed.other?.privateNotes, "synthetic-note", kind)
            XCTAssertEqual(revealed.other?.components, revealed.thisMac?.components, kind)
            XCTAssertEqual(revealed.other?.id, "", "it has no row here")
        }
    }

    /// The credential as a side has it: nothing of it is a row that a change could name.
    private func comparable(_ credential: ManagedTextCredential) -> ManagedTextCredential {
        ManagedTextCredential(
            id: credential.id, name: credential.name, value: credential.value, usageInstructions: credential.usageInstructions,
            privateNotes: credential.privateNotes, groupName: credential.groupName, environmentVariable: credential.environmentVariable,
            permission: credential.permission, expiresAt: credential.expiresAt, payloadKind: credential.payloadKind,
            originalFilename: credential.originalFilename, byteSize: credential.byteSize, contentDigest: credential.contentDigest,
            fileBytes: credential.fileBytes, components: credential.components, deletedAt: credential.deletedAt)
    }

    // MARK: Conflicts

    private func values(_ sides: SyncDecisionSides?) -> [String?] { [sides?.thisMac?.value, sides?.other?.value] }

    /// An edit on both Macs, from this Mac's pending change to its confirmed branch. The sides are the same all along, each as
    /// its choice would publish it, and a change in between makes the token an old one.
    func testTheSidesOfAnEditConflict() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        try saveNames(library, macs)
        let (_, _, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-EDIT", theirs: .allowed)
        for step in ["pending", "built", "confirmed"] {
            if step == "built" { try build(library, macs) }
            if step == "confirmed" { try confirm(library, try vault.syncBuiltVersions().map { try $0.version() }) }
            let shown = try conflict(library)
            XCTAssertEqual([shown.name, shown.macName], ["SYNTHETIC-EDIT", "B"], step)
            XCTAssertEqual(shown.waitsFor, step == "pending" ? .send : nil, step)
            XCTAssertTrue(shown.offersKeepBoth, step)
            let sides = try vault.revealSyncSides(of: shown, using: .allow)
            XCTAssertEqual(values(sides), ["synthetic-local", "synthetic-b"], step)
            XCTAssertEqual(sides.differences, [.permission, .content(component: nil)], step)
            XCTAssertEqual(sides.thisMac?.id, id, step)
        }
        let old = try conflict(library)
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        assertThrows(.changed) { try vault.syncSides(of: old) }
        assertThrows(.changed) { try vault.revealSyncSides(of: old, using: .allow) }
        let sides = try vault.syncSides(of: conflict(library))
        XCTAssertEqual([sides.thisMac?.permission, sides.other?.permission], [.hidden, .hidden], "a Hide goes with either choice")
        XCTAssertEqual(sides.differences, [.content(component: nil)])
        try resolve(library, conflict(library), .keepThisMacs)
        assertThrows(.notOpen) { try vault.syncSides(of: old) }
        vault.endManagementSession()
        XCTAssertThrowsError(try vault.syncSides(of: old)) { XCTAssertNil($0 as? SyncResolutionError, "it needs the session") }
    }

    /// A deletion has no side, so there is nothing to compare, and the credential is called what it is on the side that has it.
    func testADeletionHasNoSide() async throws {
        let (library, macs) = try await makeMember()
        try saveNames(library, macs)
        let (kept, keptID) = try remoteCredential(library, macs, "SYNTHETIC-KEPT"), (gone, goneID) = try remoteCredential(library, macs, "SYNTHETIC-GONE")
        try edit(library, keptID, "SYNTHETIC-KEPT")
        try deleteForGood(library, goneID)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", kept.version.itemID, ["B": 2], content: nil),
                                   try macs.item("B", gone.version.itemID, ["B": 3], content: Macs.credential("SYNTHETIC-BACK", value: "synthetic-b"))),
                       [.conflict, .conflict])
        for isSent in [false, true] {
            if isSent { try send(library, macs) }
            let conflicts = try library.vault.syncConflicts()
            for (item, kind, name, expected) in [(kept, SyncConflict.Kind.deletedThere, "SYNTHETIC-KEPT", ["synthetic-local", nil]),
                                                 (gone, .deletedHere, "SYNTHETIC-BACK", [nil, "synthetic-b"])] {
                let shown = try XCTUnwrap(conflicts.first { $0.itemID == item.version.itemID })
                XCTAssertEqual(shown.kind, kind)
                XCTAssertEqual([shown.name, shown.macName], [name, "B"])
                let sides = try library.vault.revealSyncSides(of: shown, using: .allow)
                XCTAssertEqual(values(sides), expected)
                XCTAssertNil(sides.differences)
                XCTAssertEqual([sides.thisMac == nil, sides.other == nil], [kind == .deletedHere, kind == .deletedThere])
            }
        }
    }

    /// One that only this Mac shows, since its side is too large, and one on a credential that was bound here without a
    /// version, whose row alone has its content.
    func testTheSidesThatNoOtherMacCouldRead() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LARGE")
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE", value: "synthetic-large", privateNotes: notes), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-LARGE", value: "synthetic-b"))), [.conflict])
        XCTAssertEqual(try build(library, macs), [])
        let large = try conflict(library)
        XCTAssertTrue(large.isLocalOnly && large.isReady && !large.offersKeepBoth)
        XCTAssertEqual(large.choices, [.keepThisMacs, .keepTheOthers])
        let sides = try vault.revealSyncSides(of: large, using: .allow)
        XCTAssertEqual(values(sides), ["synthetic-large", "synthetic-b"])
        XCTAssertEqual(sides.differences, [.privateNotes, .content(component: nil)])
        try resolve(library, large, .keepTheOthers)

        let own = try library.create("SYNTHETIC-ROW", .allowed), item = Macs.id("row")
        try library.store.writeSyncTables { tables in
            if let created = try tables.boundRecord(credentialID: own) { try tables.delete(.records, where: ["item_id": created.itemID.rawValue]) }
            try tables.deleteItemSends()
        }
        try vault.initializeSyncPermissions(libraryID: library.libraryID, allowRemote: true,
                                            bindings: [.init(credentialID: own, itemID: item, binding: .local)])
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 4], content: Macs.credential(
            "SYNTHETIC-ROW", value: "synthetic-b", permission: .allowed))), [.conflict])
        let bound = try conflict(library)
        XCTAssertEqual(bound.kind, .edit)
        XCTAssertEqual(bound.name, "SYNTHETIC-ROW")
        let row = try vault.revealSyncSides(of: bound, using: .allow)
        XCTAssertEqual(values(row), ["synthetic-SYNTHETIC-ROW", "synthetic-b"])
        XCTAssertEqual(row.differences, [.content(component: nil)])
    }

    /// The credential is bound, but neither a version nor an outgoing update supplies its content.
    func rowWithoutVersion(_ library: SyncPermissionLibrary) throws -> (String, SyncID) {
        let id = try library.create("SYNTHETIC-ROW", .allowed)
        let item = try library.store.writeSyncTables { tables in
            try tables.deleteItemSends()
            return try XCTUnwrap(tables.boundRecord(credentialID: id)).itemID
        }
        return (id, item)
    }

    func testABranchShowsTheBoundRowsContentWithoutAKnownVersion() async throws {
        let (library, macs) = try await makeMember(), (_, item) = try rowWithoutVersion(library)
        let branch = try macs.item("B", Macs.id("row branch source"), ["B": 4], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ROW", value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        let shown = try conflict(library)
        let sides = try library.vault.revealSyncSides(of: shown, using: .allow)
        XCTAssertEqual(values(sides), ["synthetic-SYNTHETIC-ROW", "synthetic-b"])
    }

    // MARK: Holds

    /// What each hold says of itself: the credential's name, also for a deletion and a cleanup, which name none, who wrote it,
    /// and whether that Mac was removed. A cleanup has no sides.
    func testWhatAHoldSaysOfItself() async throws {
        for isRemoved in [true, false] {
            let (library, macs) = try await makeMember(), vault = library.vault
            try saveNames(library, macs)
            var ids: [String: String] = [:]
            for name in ["EDITED", "DELETED", "ORIGINAL"] {
                XCTAssertEqual(try receive(library, macs, try macs.item("A", Macs.id(name), ["A": 5], content: Macs.credential(
                    "SYNTHETIC-\(name)", value: "synthetic-a"))), [.applied])
                ids[name] = try credentialID(library, Macs.id(name))
            }
            if isRemoved { try await macs.remove("B", by: "A") } else {
                try await macs.leave("B")
                try await macs.rotate(by: "A")
            }
            try depart(library, macs)
            let branch = Macs.id("branch"), other = Macs.id("other branch"), original = Macs.id("ORIGINAL")
            XCTAssertEqual(try receive(
                library, macs,
                try macs.item("B", Macs.id("EDITED"), ["A": 4, "B": 1], content: Macs.credential("SYNTHETIC-THEIRS", value: "synthetic-b")),
                try macs.item("B", Macs.id("DELETED"), ["A": 4, "B": 2], content: nil),
                try macs.item("B", branch, ["B": 3], kind: .branch, origin: original, content: Macs.credential("SYNTHETIC-BRANCH", value: "synthetic-b")),
                try macs.item("B", other, ["B": 4], kind: .branch, origin: original, resolves: [Macs.digest("one"), Macs.digest("two")], content: nil)
            ), [.held, .held, .held, .held])
            let holds = Dictionary(uniqueKeysWithValues: try vault.syncHolds().map { ($0.itemID, $0) })
            let expected: [(SyncID, SyncHold.Kind, String, id: String, isDeletion: Bool, values: [String?]?)] = [
                (Macs.id("EDITED"), .credential, "SYNTHETIC-THEIRS", "EDITED", false, ["synthetic-a", "synthetic-b"]),
                (Macs.id("DELETED"), .credential, "SYNTHETIC-DELETED", "DELETED", true, ["synthetic-a", nil]),
                (branch, .branch, "SYNTHETIC-BRANCH", "ORIGINAL", false, ["synthetic-a", "synthetic-b"]),
                (other, .cleanup, "SYNTHETIC-ORIGINAL", "ORIGINAL", true, nil)
            ]
            XCTAssertEqual(holds.count, expected.count)
            for (item, kind, name, id, isDeletion, expectedValues) in expected {
                let hold = try XCTUnwrap(holds[item])
                XCTAssertEqual(hold.kind, kind)
                XCTAssertEqual([hold.name, hold.macName, hold.credentialID], [name, "B", ids[id]])
                XCTAssertEqual([hold.isDeletion, hold.wasRemoved, hold.discardDeletes], [isDeletion, isRemoved, false], name)
                XCTAssertEqual(hold.writerAdmission, macs.admissions["B"])
                XCTAssertNil(hold.waitsFor, name)
                XCTAssertEqual(try vault.syncSides(of: hold) == nil, expectedValues == nil, name)
                let sides = try vault.revealSyncSides(of: hold, using: .allow)
                XCTAssertEqual(sides.map(values), expectedValues, name)
            }

            // A change of this Mac's makes the token an old one. While the hold is open, only a Hide is taken.
            let old = try XCTUnwrap(holds[Macs.id("EDITED")]), id = try XCTUnwrap(ids["EDITED"])
            try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            assertThrows(.changed) { try vault.syncSides(of: old) }
            assertThrows(.changed) { try vault.revealSyncSides(of: old, using: .allow) }
        }
    }

    /// Two Macs that were removed changed one credential. The change that stands here is decided first, because it decides what
    /// this Mac's side is, and until then nothing is said about the other.
    func testTheVersionThatStandsHereComesFirst() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault, item = Macs.id("both")
        try saveNames(library, macs)
        let fromB = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-BOTH", value: "synthetic-b"))
        let fromC = try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-BOTH", value: "synthetic-c"))
        let branch = try macs.item("A", Macs.id("branch"), ["A": 1], kind: .branch, origin: item, content: Macs.credential(
            "SYNTHETIC-BOTH", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, fromC, branch), [.applied, .conflict])
        try await macs.remove("B", by: "A")
        try await macs.remove("C", by: "A")
        try depart(library, macs)
        XCTAssertEqual(try receive(library, macs, fromB), [.held])
        let first = SyncDecisionWait.heldVersion(admission: try XCTUnwrap(macs.admissions["C"]), macName: "C")
        let holds = try vault.syncHolds()
        let standing = try XCTUnwrap(holds.first { $0.digest == fromC.version.digest })
        let waiting = try XCTUnwrap(holds.first { $0.digest == fromB.version.digest })
        XCTAssertEqual([standing.waitsFor, waiting.waitsFor], [nil, first])
        XCTAssertEqual([standing.discardDeletes, waiting.discardDeletes], [true, false], "nothing else of the credential counts here")
        assertThrows(.notReady) { try vault.syncSides(of: waiting) }
        let shown = try conflict(library)
        XCTAssertEqual(shown.waitsFor, first)
        assertThrows(.notReady) { try vault.syncSides(of: shown) }

        try decideHold(library, standing, .keep)
        let next = try hold(library)
        XCTAssertNil(next.waitsFor)
        XCTAssertFalse(next.discardDeletes)
        let sides = try vault.revealSyncSides(of: next, using: .allow)
        XCTAssertEqual(values(sides), ["synthetic-c", "synthetic-b"])
    }

    // MARK: Names

    /// The invisible joiner in an emoji is no part of a credential's name, so the Mac's name goes into it without.
    func testAMacNameWithAJoinerWorksInKeepBoth() async throws {
        let mac = "\u{1F469}\u{200D}\u{1F4BB} Mac"
        let (library, macs) = try await makeMember(adding: ["B", mac, "Here"]), vault = library.vault
        try saveNames(library, macs)
        let (remote, _) = try remoteCredential(library, macs, "SYNTHETIC-JOINER")
        try library.create("SYNTHETIC-JOINER (from \u{1F469}\u{1F4BB} Mac)", .ask)
        XCTAssertEqual(try receive(library, macs, try macs.item(mac, Macs.id("branch"), [mac: 1], kind: .branch, origin: remote.version.itemID,
                                                                content: Macs.credential("SYNTHETIC-JOINER", value: "synthetic-other"))), [.conflict])
        let shown = try conflict(library), name = try XCTUnwrap(shown.macName)
        XCTAssertEqual(name, mac)
        XCTAssertThrowsError(try vault.freeSyncName(for: "SYNTHETIC-JOINER") { _ in "(from \(name))" })
        func suffix(_ number: Int) -> String { "(from \(SyncMacName.fitting(name))" + (number == 1 ? ")" : " \(number))") }
        let free = try vault.freeSyncName(for: "SYNTHETIC-JOINER", renameSuffix: suffix)
        XCTAssertEqual(free, "SYNTHETIC-JOINER (from \u{1F469}\u{1F4BB} Mac 2)", "the first one is taken")
        try vault.resolveSyncConflict(shown, choice: .keepBoth, renameSuffix: suffix, using: .allow)
        XCTAssertTrue(try vault.listTextCredentials().contains { $0.name == free })
        XCTAssertEqual(SyncMacName.fitting("\u{200D}\n "), "Mac", "something is left of every name")
        XCTAssertEqual(SyncMacName.fitting(" Synthetic Mac "), "Synthetic Mac")
    }

    /// What the lists name outlives the membership, the identity and the next binding, as the decisions do until this Mac is a
    /// member again.
    func testTheListsNameTheMacsOfAnEndedMembership() async throws {
        for ending in Self.endings {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault
            try saveNames(library, macs)
            _ = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
            try library.create("SYNTHETIC-TAKEN", .ask)
            XCTAssertEqual(try receive(
                library, macs, try macs.item("B", Macs.id("taken"), ["B": 7], content: Macs.credential("SYNTHETIC-TAKEN")),
                try macs.item("C", Macs.id("held"), ["C": 1], content: Macs.credential("SYNTHETIC-HELD"))), [.collision, .applied])
            try await macs.remove("C", by: "A")
            try depart(library, macs)
            func names() throws -> [String?] {
                try vault.syncConflicts().map(\.macName) + vault.syncCollisions().map(\.macName) + vault.syncHolds().map(\.macName)
                    + vault.syncCredentialsToChange().map(\.macName)
            }
            XCTAssertEqual(try names(), ["B", "B", "C", "C"], "\(ending)")
            try end(library, as: ending)
            if ending == .reset { try library.store.writeSyncTables { try $0.deleteIdentityState() } }
            XCTAssertEqual(try names(), ["B", "B", "C", "C"], "\(ending)")
            _ = try vault.beginSyncBinding(libraryID: Macs.id("another library"), userRecordName: "synthetic")
            XCTAssertEqual(try names(), ["B", "B", "C", "C"], "\(ending)")
        }
    }
}
