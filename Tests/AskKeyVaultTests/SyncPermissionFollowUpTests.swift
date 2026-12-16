import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c items 2 to 4: a restriction that applied alone survives turning Use Allow from other Macs on, a toggle that
/// publishes nothing never marks a permission as chosen, and a covered hold that closes the last decision fulfils
/// the Hide intent. Synthetic values only.
final class SyncPermissionFollowUpTests: SyncConflictTestCase {
    /// #455 Fable R1-5: a frozen Mac applies only the restriction of a dominating Ask over a synced Allow. Turning
    /// Use Allow from other Macs on keeps that Ask until the version applies; a later Allow applies in full.
    func testARestrictionAppliedAloneSurvivesTurningUseAllowOn() async throws {
        let (library, macs) = try await makeMember(allowRemote: false)
        let item = Macs.id("restricted alone")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-RESTRICTED", permission: .allowed))), [.applied])
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.row(id), .ask, "the setting is off")
        let ask = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-RESTRICTED", value: "held"))
        XCTAssertEqual(try receive(library, macs, ask, frozen: true), [.restricted])
        XCTAssertEqual(try library.state(id).synced, .allowed, "the version it did not replace yet")
        try library.vault.turnOnSyncAllowRemote(libraryID: library.libraryID, frozen: false, using: .allow)
        XCTAssertEqual(try library.row(id), .ask, "the restriction stays")
        XCTAssertEqual(try library.state(id).base, .ask)
        XCTAssertEqual(try receive(library, macs, ask), [.applied])
        XCTAssertEqual(try library.row(id), .ask)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
            "SYNTHETIC-RESTRICTED", value: "later", permission: .allowed))), [.applied])
        XCTAssertEqual(try library.row(id), .allowed, "a version that applies in full ends it")
        try library.vault.turnOffSyncAllowRemote(libraryID: library.libraryID, frozen: false)
        try library.vault.turnOnSyncAllowRemote(libraryID: library.libraryID, frozen: false, using: .allow)
        XCTAssertEqual(try library.row(id), .allowed, "nothing of the ended restriction is left")
    }

    /// R4 Astra R2-1: with the setting off, a toggle publishes nothing, so the pending change's permission, which an
    /// edit carried, is not marked as the person's choice.
    func testALocalOnlyToggleNeverMarksTheInheritedPermissionAsChosen() async throws {
        let (library, macs) = try await makeMember(allowRemote: false)
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-TOGGLE", permission: .allowed)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-TOGGLE", value: "synthetic-edit",
                                                                 permission: .ask), using: .allow)
        let edited = try intent(library, credential: id)
        XCTAssertNotNil(edited.revision)
        XCTAssertNil(edited.choosesPermission)
        try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try library.row(id), .allowed, "the local choice")
        let toggled = try intent(library, credential: id)
        XCTAssertEqual(toggled.permission, edited.permission, "nothing new is published")
        XCTAssertNil(toggled.choosesPermission, "the permission the edit carried is not the person's choice")
    }

    /// #455 Astra R1-3, at a new place: an eligible version that covers the last open hold fulfils a Hide intent
    /// whose Hidden version is then current, as a cleanup closing the last decision does, so a later unhide on
    /// another Mac applies without Hidden published over it.
    func testACoveredHoldClosingTheLastDecisionFulfilsTheHideIntent() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("fulfilled by coverage")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-COVERED-HIDE"))), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
            "SYNTHETIC-COVERED-HIDE", value: "synthetic-b"))), [.held])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try send(library, macs).first)
        XCTAssertTrue(try library.state(id).hasHideIntent, "a hold is still open")
        let here = hidden.vector.counter(for: try self.here(macs))
        let covering = try macs.item("A", item, ["A": 2, "B": 1, "Here": here], content: Macs.credential(
            "SYNTHETIC-COVERED-HIDE", value: "synthetic-a", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertFalse(try library.state(id).hasHideIntent, "fulfilled")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3, "B": 1, "Here": here],
                                                               content: Macs.credential("SYNTHETIC-COVERED-HIDE",
                                                                                        value: "synthetic-a"))),
                       [.applied])
        XCTAssertEqual(try library.row(id), .ask)
        XCTAssertEqual(try build(library, macs), [], "no Hidden published over the unhide")
    }
}
