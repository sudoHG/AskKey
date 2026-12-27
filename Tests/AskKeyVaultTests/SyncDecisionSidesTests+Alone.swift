import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Without a library nothing is built, sent or confirmed any more, so no decision waits for that. In a library each of them
/// waits, and after every way in which a membership ends the person can decide it.
extension SyncDecisionSidesTests {
    private typealias Library = SyncPermissionLibrary

    /// Sets up one library for each ending and choice, checks that what is open waits there for `wait`, ends the membership
    /// and hands it over.
    private func afterEachEnding<Choice>(_ choices: [Choice], waitsFor wait: SyncDecisionWait? = .send,
                                         _ prepare: (Library, Macs) async throws -> Void,
                                         _ check: (Library, Choice, String) throws -> Void) async throws {
        for ending in Self.endings {
            for choice in choices {
                let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), message = "\(ending), \(choice)"
                try await prepare(library, macs)
                try saveNames(library, macs)
                let waits = try library.vault.syncConflicts().map(\.waitsFor) + library.vault.syncHolds().map(\.waitsFor)
                XCTAssertEqual(waits, [wait], message)
                try end(library, as: ending)
                try check(library, choice, message)
                XCTAssertEqual(try library.vault.syncConflicts(), [], message)
                XCTAssertEqual(try library.vault.syncHolds(), [], message)
            }
        }
    }

    /// This Mac's side of a conflict is pending, or built and not confirmed. It is decided like one that is shown here alone,
    /// so without Keep Both, though the stored reason still says that the other Mac has a conflict too.
    func testAnUnsentSideIsDecidedWithoutALibrary() async throws {
        for isBuilt in [false, true] {
            try await afterEachEnding([SyncResolutionChoice.keepThisMacs, .keepTheOthers], { library, macs in
                let (remote, id) = try self.remoteCredential(library, macs, "SYNTHETIC-UNSENT")
                try self.edit(library, id, "SYNTHETIC-UNSENT")
                if isBuilt { XCTAssertEqual(try self.build(library, macs).count, 1) }
                XCTAssertEqual(try self.receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
                    "SYNTHETIC-UNSENT", value: "synthetic-b"))), [.conflict])
            }, { library, choice, message in
                let message = "\(message), built: \(isBuilt)", shown = try self.conflict(library)
                XCTAssertNil(shown.waitsFor, message)
                XCTAssertFalse(shown.isLocalOnly, message)
                XCTAssertEqual(shown.choices, [.keepThisMacs, .keepTheOthers], message)
                let sides = try library.vault.revealSyncSides(of: shown, using: .allow)
                XCTAssertEqual([sides.thisMac?.value, sides.other?.value], ["synthetic-local", "synthetic-b"], message)
                self.assertThrows(.choiceNotOffered, message) { try self.resolve(library, shown, .keepBoth) }
                try self.resolve(library, shown, choice)
                XCTAssertEqual(try self.value(library, try XCTUnwrap(shown.credentialID)),
                               choice == .keepThisMacs ? "synthetic-local" : "synthetic-b", message)
            })
        }
    }

    /// The same for one that was deleted here, or there.
    func testAnUnsentDeletionIsDecidedWithoutALibrary() async throws {
        for isDeletedHere in [true, false] {
            try await afterEachEnding([SyncResolutionChoice.keepTheEdit, .acceptTheDeletion], { library, macs in
                let (remote, id) = try self.remoteCredential(library, macs, "SYNTHETIC-DELETED")
                if isDeletedHere { try self.deleteForGood(library, id) } else { try self.edit(library, id, "SYNTHETIC-DELETED") }
                let theirs = isDeletedHere ? try Macs.credential("SYNTHETIC-DELETED", value: "synthetic-b") : nil
                XCTAssertEqual(try self.receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: theirs)), [.conflict])
            }, { library, choice, message in
                let shown = try self.conflict(library)
                XCTAssertNil(shown.waitsFor, message)
                XCTAssertEqual(shown.kind, isDeletedHere ? .deletedHere : .deletedThere, message)
                try self.resolve(library, shown, choice)
                let kept = try library.vault.listTextCredentials()
                XCTAssertEqual(kept.map(\.name), choice == .keepTheEdit ? ["SYNTHETIC-DELETED"] : [], message)
                if let id = kept.first?.id {
                    XCTAssertEqual(try self.value(library, id), isDeletedHere ? "synthetic-b" : "synthetic-local", message)
                }
            })
        }
    }

    /// Keep cannot replace a local content send once its library has ended and nothing can build that send.
    func testAWaitingContentCannotBeKeptWithoutALibrary() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("parked change")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-PARKED"))), [.applied])
        let id = try credentialID(library, item)
        try edit(library, id, "SYNTHETIC-PARKED")
        try await macs.remove("B", by: "A")
        try depart(library, macs)
        let held = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential("SYNTHETIC-PARKED", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try end(library)

        XCTAssertEqual(try hold(library).choices, [.discard])
    }

    /// A second branch, or one that is held, on a credential whose conflict was decided and never sent.
    func testADecisionAfterAnUnsentResolutionIsMadeWithoutALibrary() async throws {
        func prepare(_ library: Library, _ macs: Macs, _ second: String) async throws -> SyncID {
            let (remote, _) = try remoteCredential(library, macs, "SYNTHETIC-TWICE"), item = remote.version.itemID
            let first = try macs.item("B", Macs.id("first"), ["B": 5], kind: .branch, origin: item, content: Macs.credential(
                "SYNTHETIC-TWICE", value: "synthetic-first"))
            let next = try macs.item(second, Macs.id("second"), [second: 6], kind: .branch, origin: item, content: Macs.credential(
                "SYNTHETIC-TWICE", value: "synthetic-second"))
            XCTAssertEqual(try receive(library, macs, first), [.conflict])
            if second == "C" { try await macs.remove("C", by: "A") }
            XCTAssertEqual(try receive(library, macs, next), [second == "C" ? .held : .conflict])
            try resolve(library, conflict(library, source: first.version.itemID.rawValue), .keepTheOthers)
            return item
        }
        try await afterEachEnding([SyncResolutionChoice.keepThisMacs, .keepTheOthers], { _ = try await prepare($0, $1, "B") }, { library, choice, message in
            let shown = try self.conflict(library)
            XCTAssertNil(shown.waitsFor, message)
            let sides = try library.vault.revealSyncSides(of: shown, using: .allow)
            XCTAssertEqual([sides.thisMac?.value, sides.other?.value], ["synthetic-first", "synthetic-second"], message)
            try self.resolve(library, shown, choice)
            XCTAssertEqual(try self.value(library, try XCTUnwrap(shown.credentialID)),
                           choice == .keepThisMacs ? "synthetic-first" : "synthetic-second", message)
        })
        try await afterEachEnding([SyncHoldChoice.keep, .discard], { _ = try await prepare($0, $1, "C") }, { library, choice, message in
            let shown = try self.hold(library)
            XCTAssertNil(shown.waitsFor, message)
            XCTAssertEqual(shown.choices, [.keep, .discard], message)
            try self.decideHold(library, shown, choice)
            XCTAssertEqual(try self.value(library, try XCTUnwrap(shown.credentialID)),
                           choice == .discard ? "synthetic-first" : "synthetic-second", message)
        })
    }

    /// A branch of a credential whose only version a Discard gave up, for this Mac's edit of it, and that edit was never sent.
    /// This Mac's side is the edit.
    func testABranchOfACredentialThatADiscardLeftEditedIsDecidedWithoutALibrary() async throws {
        func prepare(_ library: Library, _ macs: Macs, writer: String) async throws {
            let item = Macs.id("left edited")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-EDITED"))), [.applied])
            try edit(library, credentialID(library, item), "SYNTHETIC-EDITED")
            try await macs.remove("B", by: "A")
            if writer == "C" { try await macs.remove("C", by: "A") }
            try depart(library, macs)
            XCTAssertEqual(try receive(library, macs, try macs.item(writer, Macs.id("branch"), [writer: 1], kind: .branch, origin: item,
                                                                    content: Macs.credential("SYNTHETIC-EDITED", value: "synthetic-branch"))),
                           [writer == "C" ? .held : .conflict])
            try decideHold(library, try XCTUnwrap(library.vault.syncHolds().first { $0.itemID == item }), .discard)
        }
        func assertDecided(_ library: Library, takesBranch: Bool, _ message: String) throws {
            let values = try library.vault.listTextCredentials().map { try self.value(library, $0.id) }
            XCTAssertEqual(values, [takesBranch ? "synthetic-branch" : "synthetic-local"], message)
        }
        try await afterEachEnding([SyncResolutionChoice.keepThisMacs, .keepTheOthers], { try await prepare($0, $1, writer: "A") }, { library, choice, message in
            let shown = try self.conflict(library)
            XCTAssertNil(shown.waitsFor, message)
            XCTAssertEqual(shown.kind, .edit, message)
            let sides = try library.vault.revealSyncSides(of: shown, using: .allow)
            XCTAssertEqual([sides.thisMac?.value, sides.other?.value], ["synthetic-local", "synthetic-branch"], message)
            try self.resolve(library, shown, choice)
            try assertDecided(library, takesBranch: choice == .keepTheOthers, message)
        })
        try await afterEachEnding([SyncHoldChoice.keep, .discard], { try await prepare($0, $1, writer: "C") }, { library, choice, message in
            let shown = try self.hold(library)
            XCTAssertNil(shown.waitsFor, message)
            XCTAssertEqual(shown.choices, [.keep, .discard], message)
            XCTAssertFalse(shown.discardDeletes, message)
            let sides = try XCTUnwrap(library.vault.revealSyncSides(of: shown, using: .allow))
            XCTAssertEqual([sides.thisMac?.value, sides.other?.value], ["synthetic-local", "synthetic-branch"], message)
            try self.decideHold(library, shown, choice)
            try assertDecided(library, takesBranch: choice == .keep, message)
        })
    }

    /// A branch of a credential whose only version a Discard has deleted, and that deletion was never sent. This Mac's side is
    /// the deletion.
    func testABranchOfADiscardedCredentialIsDecidedWithoutALibrary() async throws {
        func prepare(_ library: Library, _ macs: Macs, writer: String) async throws {
            let item = Macs.id("discarded")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-DISCARDED"))), [.applied])
            try await macs.remove("B", by: "A")
            if writer == "C" { try await macs.remove("C", by: "A") }
            try depart(library, macs)
            XCTAssertEqual(try receive(library, macs, try macs.item(writer, Macs.id("branch"), [writer: 1], kind: .branch, origin: item,
                                                                    content: Macs.credential("SYNTHETIC-DISCARDED", value: "synthetic-branch"))),
                           [writer == "C" ? .held : .conflict])
            try decideHold(library, try XCTUnwrap(library.vault.syncHolds().first { $0.itemID == item }), .discard)
        }
        func assertDecided(_ library: Library, isKept: Bool, _ message: String) throws {
            let values = try library.vault.listTextCredentials().map { try self.value(library, $0.id) }
            XCTAssertEqual(values, isKept ? ["synthetic-branch"] : [], message)
            XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.name), ["SYNTHETIC-DISCARDED"], message)
        }
        try await afterEachEnding([SyncResolutionChoice.keepTheEdit, .acceptTheDeletion], { try await prepare($0, $1, writer: "A") }, { library, choice, message in
            let shown = try self.conflict(library)
            XCTAssertNil(shown.waitsFor, message)
            XCTAssertEqual(shown.kind, .deletedHere, message)
            let sides = try library.vault.syncSides(of: shown)
            XCTAssertNil(sides.thisMac, message)
            XCTAssertNotNil(sides.other, message)
            try self.resolve(library, shown, choice)
            try assertDecided(library, isKept: choice == .keepTheEdit, message)
        })
        try await afterEachEnding([SyncHoldChoice.keep, .discard], { try await prepare($0, $1, writer: "C") }, { library, choice, message in
            let shown = try self.hold(library)
            XCTAssertNil(shown.waitsFor, message)
            XCTAssertTrue(shown.discardDeletes, message)
            try self.decideHold(library, shown, choice)
            try assertDecided(library, isKept: choice == .keep, message)
        })
    }

    /// The branch of this Mac's that a Keep queued again, because the kept version covers what was published of it.
    func testABranchThatAKeepQueuedAgainIsDecidedWithoutALibrary() async throws {
        try await afterEachEnding([SyncResolutionChoice.keepThisMacs, .keepTheOthers], { library, macs in
            let item = Macs.id("again")
            XCTAssertEqual(try self.receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-AGAIN"))), [.applied])
            try self.edit(library, self.credentialID(library, item), "SYNTHETIC-AGAIN")
            XCTAssertEqual(try self.receive(library, macs, try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
                "SYNTHETIC-AGAIN", value: "synthetic-b"))), [.conflict])
            try self.send(library, macs)
            try await macs.remove("B", by: "A")
            try self.depart(library, macs)
            try self.decideHold(library, self.hold(library), .keep)
        }, { library, choice, message in
            let shown = try self.conflict(library)
            XCTAssertNil(shown.waitsFor, message)
            let sides = try library.vault.revealSyncSides(of: shown, using: .allow)
            XCTAssertEqual([sides.thisMac?.value, sides.other?.value], ["synthetic-b", "synthetic-local"], message)
            try self.resolve(library, shown, choice)
            XCTAssertEqual(try self.value(library, try XCTUnwrap(shown.credentialID)),
                           choice == .keepThisMacs ? "synthetic-b" : "synthetic-local", message)
        })
    }

    /// The original of a held branch never came, and never will: only Discard is left, and it just marks the branch decided.
    func testAHeldBranchWithoutItsOriginalIsDiscardedWithoutALibrary() async throws {
        try await afterEachEnding([SyncHoldChoice.discard], waitsFor: .original, { library, macs in
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try self.receive(library, macs, try macs.item("B", Macs.id("branch"), ["B": 1], kind: .branch, origin: Macs.id("nowhere"),
                                                                         content: Macs.credential("SYNTHETIC-NOWHERE"))), [.held])
        }, { library, choice, message in
            let shown = try self.hold(library)
            XCTAssertNil(shown.waitsFor, message)
            XCTAssertEqual(shown.choices, [.discard], message)
            XCTAssertFalse(shown.discardDeletes, "\(message): there is nothing to delete")
            let sides = try XCTUnwrap(library.vault.syncSides(of: shown))
            XCTAssertNil(sides.thisMac, message)
            XCTAssertEqual(sides.other?.name, "SYNTHETIC-NOWHERE", message)
            try self.decideHold(library, shown, .keep)
            XCTAssertEqual(try self.hold(library), shown, message)
            let before = try self.storedRows(library).filter { $0.key != "sync_held" }
            try self.decideHold(library, shown, choice)
            XCTAssertEqual(try self.storedRows(library).filter { $0.key != "sync_held" }, before, message)
        })
    }

    /// A row without a known version is not a side that Discard can publish for a held branch.
    func testAHeldBranchWithOnlyARowHasNoSideWithoutALibrary() async throws {
        let (library, macs) = try await makeMember(), (own, item) = try rowWithoutVersion(library)
        try await macs.remove("B", by: "A")
        let branch = try macs.item("B", Macs.id("branch"), ["B": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ROW", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, branch), [.held])
        XCTAssertEqual(try hold(library).waitsFor, .original)
        try end(library)

        let held = try hold(library)
        XCTAssertNil(held.waitsFor)
        XCTAssertEqual(held.choices, [.discard])
        XCTAssertFalse(held.discardDeletes)
        let sides = try XCTUnwrap(library.vault.revealSyncSides(of: held, using: .allow))
        XCTAssertNil(sides.thisMac)
        XCTAssertEqual(sides.other?.value, "synthetic-b")
        try decideHold(library, held, .discard)
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try value(library, own), "synthetic-SYNTHETIC-ROW")
    }

    /// The version that stands here and a name collision still come before a conflict. They are decided one after another.
    func testWhatComesFirstStillDoesWithoutALibrary() async throws {
        for ending in Self.endings {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault, item = Macs.id("ordered")
            XCTAssertEqual(try receive(library, macs, try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-ORDERED"))), [.applied])
            let id = try credentialID(library, item)
            try edit(library, id, "SYNTHETIC-ORDERED")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
                "SYNTHETIC-ORDERED", value: "synthetic-b"))), [.conflict])
            try await macs.remove("C", by: "A")
            try depart(library, macs)
            try saveNames(library, macs)
            try end(library, as: ending)
            XCTAssertEqual(try conflict(library).waitsFor, .heldVersion(admission: try XCTUnwrap(macs.admissions["C"]), macName: "C"), "\(ending)")
            try decideHold(library, hold(library), .discard)
            let shown = try conflict(library)
            XCTAssertNil(shown.waitsFor, "\(ending)")
            try resolve(library, shown, .keepThisMacs)
            XCTAssertEqual(try value(library, id), "synthetic-local", "\(ending)")
            XCTAssertEqual(try vault.syncConflicts(), [], "\(ending)")
        }
        for ending in Self.endings {
            let (library, macs) = try await makeMember(), vault = library.vault
            let shown = try branchConflict(library, macs, "SYNTHETIC-NAMED") { $0.components[0].value = .text("synthetic-b") }
            try library.create("SYNTHETIC-TAKEN", .ask)
            XCTAssertEqual(try receive(library, macs, try macs.item("A", shown.itemID, ["A": 2], content: Macs.credential("SYNTHETIC-TAKEN"))),
                           [.collision])
            XCTAssertEqual(try conflict(library).waitsFor, .collision, "\(ending)")
            try end(library, as: ending)
            XCTAssertEqual(try conflict(library).waitsFor, .collision, "\(ending)")
            let collision = try XCTUnwrap(vault.syncCollisions().first)
            XCTAssertNil(collision.waitsFor, "\(ending)")
            try vault.resolveSyncCollision(itemID: collision.itemID, digest: collision.digest, choice: .discard, renameSuffix: { "\($0)" }, using: .allow)
            let next = try conflict(library)
            XCTAssertNil(next.waitsFor, "\(ending)")
            try resolve(library, next, .keepTheOthers)
            XCTAssertEqual(try value(library, try XCTUnwrap(next.credentialID)), "synthetic-b", "\(ending)")
        }
    }

    /// The same for a side of this Mac's that was never sent: a version that is held on the same credential, or that collides
    /// with another name, is decided first.
    func testAHeldVersionAndACollisionComeBeforeAnUnsentSide() async throws {
        for isHeld in [true, false] {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault, item = Macs.id("unsent")
            try saveNames(library, macs)
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-UNSENT"))), [.applied])
            let id = try credentialID(library, item)
            if isHeld {
                try edit(library, id, "SYNTHETIC-UNSENT")
                try await macs.remove("B", by: "A")
                XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
                    "SYNTHETIC-UNSENT", value: "synthetic-b"))), [.held])
            } else {
                try library.create("SYNTHETIC-TAKEN", .ask)
                XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-TAKEN"))), [.collision])
                // Nothing else is taken while a collision is open.
                try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            }
            XCTAssertEqual(try receive(library, macs, try macs.item("C", item, ["A": 1, "C": 1], content: Macs.credential(
                "SYNTHETIC-UNSENT", value: "synthetic-c"))), [.conflict])
            let first: SyncDecisionWait = isHeld ? .heldVersion(admission: try XCTUnwrap(macs.admissions["B"]), macName: "B") : .collision
            XCTAssertEqual(try conflict(library).waitsFor, first)
            try end(library)
            XCTAssertEqual(try conflict(library).waitsFor, first)
            assertThrows(.notReady) { try resolve(library, conflict(library), .keepThisMacs) }
            if isHeld {
                try decideHold(library, hold(library), .discard)
            } else {
                let collision = try XCTUnwrap(vault.syncCollisions().first)
                try vault.resolveSyncCollision(itemID: collision.itemID, digest: collision.digest, choice: .discard, renameSuffix: { "\($0)" }, using: .allow)
            }
            XCTAssertNil(try conflict(library).waitsFor)
            try resolve(library, conflict(library), .keepThisMacs)
            XCTAssertEqual(try value(library, id), isHeld ? "synthetic-local" : "synthetic-value")
            XCTAssertEqual(try library.row(id), isHeld ? .ask : .hidden)
        }
    }
}
