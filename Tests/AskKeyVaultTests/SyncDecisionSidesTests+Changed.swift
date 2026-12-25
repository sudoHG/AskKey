import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What the person saw of a decision is what they decide: a change of it that sends nothing makes the decision an old one too,
/// and what is listed as ready can also be opened.
extension SyncDecisionSidesTests {
    private func permissions(_ sides: SyncDecisionSides?) -> [CredentialPermission?] { [sides?.thisMac?.permission, sides?.other?.permission] }

    /// A Hide of a credential that is Hidden already has nothing to send, but it goes with either choice.
    func testAHideOfAHiddenCredentialChangesTheOtherSide() async throws {
        for isHeld in [true, false] {
            let (library, macs) = try await makeMember(), vault = library.vault, item = Macs.id("hidden")
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
                "SYNTHETIC-HIDDEN", permission: .hidden))), [.applied])
            if isHeld { try await macs.remove("B", by: "A") }
            XCTAssertEqual(try receive(library, macs, try macs.item("B", Macs.id("branch"), ["B": 1], kind: .branch, origin: item,
                                                                    content: Macs.credential("SYNTHETIC-HIDDEN", value: "synthetic-b"))),
                           [isHeld ? .held : .conflict])
            func hide() throws {
                try vault.updateCredentialPermission(id: credentialID(library, item), permission: .hidden, using: .allow)
                XCTAssertNil(try library.store.readSyncTables { try $0.pendingIntent(item) }, "nothing to send")
            }
            if isHeld {
                let old = try hold(library)
                XCTAssertEqual(permissions(try vault.syncSides(of: old)), [.hidden, .ask])
                try hide()
                assertChanged(library, old)
                XCTAssertEqual(permissions(try vault.syncSides(of: hold(library))), [.hidden, .hidden])
            } else {
                let old = try conflict(library)
                XCTAssertEqual(permissions(try vault.syncSides(of: old)), [.hidden, .ask])
                try hide()
                assertChanged(library, old)
                XCTAssertEqual(permissions(try vault.syncSides(of: conflict(library))), [.hidden, .hidden])
            }
        }
    }

    /// Without a library no change of the person's reaches what waits to be sent. A Hide goes with the waiting edit that
    /// Discard keeps all the same.
    func testAHideWithoutALibraryGoesWithTheWaitingEdit() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault, item = Macs.id("held")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-HELD"))), [.applied])
        let id = try credentialID(library, item)
        try edit(library, id, "SYNTHETIC-HELD")
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
            "SYNTHETIC-HELD", value: "synthetic-b"))), [.held])
        try end(library)
        let old = try hold(library)
        XCTAssertEqual(permissions(try vault.syncSides(of: old)), [.ask, .ask])
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        assertChanged(library, old)
        XCTAssertEqual(permissions(try vault.syncSides(of: hold(library))), [.hidden, .hidden])
        try decideHold(library, hold(library), .discard)
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try value(library, id), "synthetic-local")
    }

    /// A side that is shown here alone can still be edited, without a library too. Then only its row has the edit, which is what
    /// the person sees and decides.
    func testAnEditWithoutALibraryIsTheSideShown() async throws {
        for choice in [SyncResolutionChoice.keepThisMacs, .keepTheOthers] {
            let (library, macs) = try await makeMember(), vault = library.vault
            let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LARGE")
            let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
            _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE", value: "synthetic-large", privateNotes: notes), using: .allow)
            XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
                "SYNTHETIC-LARGE", value: "synthetic-b"))), [.conflict])
            XCTAssertEqual(try build(library, macs), [])
            try end(library)
            let old = try conflict(library)
            XCTAssertTrue(old.isLocalOnly)
            XCTAssertEqual(try vault.revealSyncSides(of: old, using: .allow).thisMac?.value, "synthetic-large")
            _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE", value: "synthetic-after"), using: .allow)
            assertChanged(library, old)
            let sides = try vault.revealSyncSides(of: conflict(library), using: .allow)
            XCTAssertEqual([sides.thisMac?.value, sides.other?.value], ["synthetic-after", "synthetic-b"])
            XCTAssertEqual(sides.differences, [.content(component: nil)], "the notes went with the edit")
            XCTAssertEqual(permissions(sides), [.ask, .ask])
            try resolve(library, conflict(library), choice)
            XCTAssertEqual(try value(library, id), choice == .keepThisMacs ? "synthetic-after" : "synthetic-b")
        }
    }

    /// The version that stands here is held, and this Mac's side of a conflict with a third Mac is on its own branch. The list
    /// says what comes first, as the sides do.
    func testAConflictOnThisMacsBranchWaitsForTheHeldVersion() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault, item = Macs.id("standing")
        try saveNames(library, macs)
        XCTAssertEqual(try receive(library, macs, try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-STANDING"))), [.applied])
        try edit(library, credentialID(library, item), "SYNTHETIC-STANDING")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
            "SYNTHETIC-STANDING", value: "synthetic-b"))), [.conflict])
        try send(library, macs)
        XCTAssertNil(try conflict(library).waitsFor)
        try await macs.remove("C", by: "A")
        try depart(library, macs)
        let shown = try conflict(library)
        XCTAssertEqual(shown.waitsFor, .heldVersion(admission: try XCTUnwrap(macs.admissions["C"]), macName: "C"))
        assertThrows(.notReady) { try vault.syncSides(of: shown) }
        assertThrows(.notReady) { try resolve(library, shown, .keepTheOthers) }
        try decideHold(library, hold(library), .discard)
        let next = try conflict(library)
        XCTAssertNil(next.waitsFor)
        XCTAssertEqual(try vault.revealSyncSides(of: next, using: .allow).thisMac?.value, "synthetic-local")
    }
}
