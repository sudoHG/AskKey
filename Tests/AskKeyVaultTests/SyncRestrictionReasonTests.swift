import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// The four restriction reasons and the recompute (credential-sync spec → Permissions):
/// the row holds the strictest of the base and every open cap, recomputed whenever a
/// reason opens or lifts, and a reason is lifted only by naming it. Every check reads
/// the stored row and what the Broker's own authorization lets an agent do.
final class SyncRestrictionReasonTests: SyncPermissionTestCase {
    private let heldA = Data(repeating: 0xA1, count: 32)
    private let heldB = Data(repeating: 0xB2, count: 32)

    /// A credential bound with base Allow and Use Allow from other Macs on.
    private func allowed(_ library: SyncPermissionLibrary, _ name: String = "SYNTHETIC-ALLOW") throws -> String {
        let id = try library.create(name, .allowed)
        try library.bind([id])
        XCTAssertEqual(try library.agent(id), .allowed)
        return id
    }

    func testTheRowHoldsTheStrictestOfTheBaseEveryCapAndTheHideIntent() {
        var state = SyncPermissionState(base: .allowed, synced: .allowed)
        XCTAssertEqual(state.effective, .allowed)
        state.add(.freeze)
        XCTAssertEqual(state.effective, .ask)
        state.add(.conflict(source: heldA, cap: .allowed))
        XCTAssertEqual(state.effective, .ask, "a looser cap never widens the row")
        state.add(.collision(source: heldB, cap: .hidden))
        XCTAssertEqual(state.effective, .hidden)
        state.remove(.collision, source: heldB)
        state.removeAll(.freeze)
        XCTAssertEqual(state.effective, .allowed)
        state.choose(.hidden)
        state.applyVersion(permission: .allowed, allowRemote: true)
        XCTAssertEqual(state.base, .allowed)
        XCTAssertEqual(state.effective, .hidden, "the Hide intent keeps the row Hidden over any base")
        XCTAssertEqual(CredentialPermission.strictest(.allowed, [.ask, .allowed]), .ask)
        XCTAssertEqual(SyncRestrictionReason.withdrawn(source: heldA).cap, .hidden)
        XCTAssertEqual(SyncRestrictionReason.freeze.cap, .ask)
    }

    func testFreezeConflictingAskAndThawInEveryOrder() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        // Freeze, a conflicting Ask, thaw: the conflict still caps the row.
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .approval)
        try library.vault.addSyncRestriction(.conflict(source: heldA, cap: .ask), credentialIDs: [id])
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(id), .ask, "the thaw lifts only the freeze")
        XCTAssertEqual(try library.agent(id), .approval)
        try library.vault.removeSyncRestriction(.conflict, source: heldA, credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .allowed)

        // A conflicting Hidden, freeze, lift the conflict, thaw.
        try library.vault.addSyncRestriction(.conflict(source: heldA, cap: .hidden), credentialIDs: [id])
        XCTAssertEqual(try library.agent(id), .unavailable)
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try library.vault.removeSyncRestriction(.conflict, source: heldA, credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .ask, "the freeze still holds")
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(id), .allowed)
        XCTAssertEqual(try library.agent(id), .allowed)
        XCTAssertEqual(try library.state(id).reasons, [])
    }

    func testWithdrawalAndFreezeBothWays() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        let withdrawn = SyncRestrictionReason.withdrawn(source: heldA)

        try library.vault.addSyncRestriction(withdrawn, credentialIDs: [id])
        XCTAssertEqual(try library.agent(id), .unavailable, "a withdrawn credential counts as Hidden")
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try library.vault.removeSyncRestriction(.withdrawn, source: heldA, credentialIDs: [id])
        XCTAssertEqual(try library.agent(id), .approval)
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .allowed)

        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try library.vault.addSyncRestriction(withdrawn, credentialIDs: [id])
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .unavailable, "the thaw never lifts a withdrawal")
        try library.vault.removeSyncRestriction(.withdrawn, source: heldA, credentialIDs: [id])
        XCTAssertEqual(try library.agent(id), .allowed)
    }

    func testAReasonIsLiftedOnlyByNamingIt() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        try library.vault.addSyncRestriction(.conflict(source: heldA, cap: .ask), credentialIDs: [id])
        try library.vault.addSyncRestriction(.conflict(source: heldB, cap: .ask), credentialIDs: [id])
        try library.vault.removeSyncRestriction(.conflict, source: heldA, credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .ask, "another open conflict with the same cap stays")
        try library.vault.removeSyncRestriction(.collision, source: heldB, credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .ask, "another kind with the same source is not that reason")

        // A newer conflicting version replaces the cap of the open reason; the base
        // never matches a cap back into place.
        try library.vault.addSyncRestriction(.conflict(source: heldB, cap: .hidden), credentialIDs: [id])
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: heldB, cap: .hidden)])
        try library.applyRemote(id, .hidden)
        try library.applyRemote(id, .allowed)
        XCTAssertEqual(try library.row(id), .hidden)
        try library.vault.removeSyncRestriction(.conflict, source: heldB, credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .allowed)
    }

    func testABaseChangedUnderAReasonTakesEffectWhenItLifts() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        let store = try library.store
        _ = try store.db.write { db in
            try store.updateSyncPermission(db, credentialID: id) { $0.applyRestriction(permission: .ask, allowRemote: true) }
        }
        XCTAssertEqual(try library.state(id).base, .ask, "a restriction applying alone lowers the base")
        _ = try store.db.write { db in
            try store.updateSyncPermission(db, credentialID: id) {
                $0.applyRestriction(permission: .allowed, allowRemote: true)
            }
        }
        XCTAssertEqual(try library.state(id).base, .ask, "and never raises it")
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(id), .ask)
        XCTAssertEqual(try library.agent(id), .approval)
    }

    func testLoweringRevalidatesAndRaisingDoesNot() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        let before = try library.pendingApproval(id, "before-freeze")
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        XCTAssertEqual(try library.status(before), .cancelled, "a lowering ends pending approvals")

        let duringFreeze = try library.pendingApproval(id, "during-freeze")
        try library.vault.addSyncRestriction(.conflict(source: heldA, cap: .ask), credentialIDs: [id])
        XCTAssertEqual(try library.status(duringFreeze), .pending, "an unchanged row needs no revalidation")
        try library.vault.removeSyncRestriction(.conflict, source: heldA, credentialIDs: [id])
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.status(duringFreeze), .pending, "a raise ends nothing")
        XCTAssertEqual(try library.row(id), .allowed)
    }

    func testABackgroundRecomputeNeverLiftsOrHidesAPause() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        try library.vault.pauseAgentAccess(using: .allow)
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        XCTAssertTrue(try library.vault.isAgentAccessPaused())
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertTrue(try library.vault.isAgentAccessPaused())
        try library.vault.resumeAgentAccess(using: .allow)
        XCTAssertEqual(try library.agent(id), .allowed)
    }

    func testLosingTheSyncRowLeavesTheRestrictionInTheRow() throws {
        let library = try makeLibrary()
        let id = try allowed(library)
        try library.vault.addSyncRestriction(.collision(source: heldA, cap: .hidden), credentialIDs: [id])
        _ = try library.store.writeSyncTables { try $0.delete(.records, where: ["credential_id": id]) }
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try library.agent(id), .unavailable)
        XCTAssertNil(try library.vault.syncPermissionState(credentialID: id))
        // Nothing refers to a reason any more, so lifting one restores nothing.
        try library.vault.removeSyncRestriction(.collision, source: heldA, credentialIDs: [id])
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(id), .hidden)
    }

    /// It stops neither a freeze nor a thaw for the others (#479).
    func testASyncRowThatDoesNotOpenRefusesChangesAndKeepsTheRow() throws {
        let library = try makeLibrary()
        let id = try allowed(library), other = try library.create("SYNTHETIC-READABLE", .allowed)
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try library.store.db.write {
            try $0.execute(sql: #"UPDATE "sync_records" SET "sealed" = x'00' WHERE "credential_id" = ?"#, arguments: [id])
        }
        let refused = SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        XCTAssertThrowsError(try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)) {
            XCTAssertEqual($0 as? SyncStorageError, refused)
        }
        for (frozen, view) in [(false, AgentView.allowed), (true, .approval), (false, .allowed)] {
            try library.vault.setSyncFreeze(frozen, libraryID: library.libraryID)
            XCTAssertEqual(try library.agent(other), view, "frozen: \(frozen)")
            XCTAssertEqual(try library.row(id), .ask)
            XCTAssertEqual(try library.agent(id), .approval, "readers keep the stored row")
        }
    }

    /// For the freeze cap alone, only a value that reads explicitly off keeps Allow; a
    /// missing, refused or other-library value counts as on. Each value is checked from a
    /// thawed row, so no earlier reason can stand in for it.
    func testTheFreezeCapsAllowUnlessTheSettingReadsExplicitlyOff() throws {
        let library = try makeLibrary()
        let vault = library.vault, keys = library.library.keys
        let id = try library.create("SYNTHETIC-OWN-ALLOW", .allowed)
        try library.bind([id], allowRemote: false)
        let cases: [(SyncAllowRemoteValue, Bool, () throws -> Void)] = [
            (.off, false, {}),
            (.missing, true, { keys.deviceItems[.syncAllowRemote] = nil }),
            (.refused, true, { keys.deviceItems[.syncAllowRemote] = Data("unreadable".utf8) }),
            (.otherLibrary, true, { try vault.saveSyncAllowRemote(true, libraryID: .random()) }),
            (.on, true, { try vault.saveSyncAllowRemote(true, libraryID: library.libraryID) }),
            (.off, false, { try vault.saveSyncAllowRemote(false, libraryID: library.libraryID) }),
        ]
        for (value, caps, setUp) in cases {
            try setUp()
            XCTAssertEqual(try vault.syncAllowRemote(libraryID: library.libraryID), value)
            XCTAssertFalse(try library.state(id).contains(.freeze), "\(value): thawed before the freeze")
            try vault.setSyncFreeze(true, libraryID: library.libraryID)
            XCTAssertEqual(try library.state(id).contains(.freeze), caps, "\(value)")
            XCTAssertEqual(try library.agent(id), caps ? .approval : .allowed, "\(value)")
            try vault.setSyncFreeze(false, libraryID: library.libraryID)
            XCTAssertEqual(try library.agent(id), .allowed, "\(value): the thaw lifts the cap")
        }
    }

    /// A kept mapping and a bound credential, bound in one initialization: the deleted one as the
    /// library's item, since a credential created here and deleted before it is ever built leaves no
    /// mapping, its create and delete cancelling out.
    private func keptMapping(_ library: SyncPermissionLibrary, _ deletedName: String,
                             _ keptName: String) throws -> (deleted: String, kept: String) {
        let deleted = try library.create(deletedName, .allowed)
        let kept = try library.create(keptName, .allowed)
        try library.vault.initializeSyncPermissions(libraryID: library.libraryID, allowRemote: true, bindings: [
            .init(credentialID: deleted, itemID: .random(), binding: .arrival(remote: .allowed)),
            .init(credentialID: kept, itemID: .random(), binding: .local)])
        XCTAssertEqual(try [deleted, kept].map(library.agent), [.allowed, .allowed])
        return (deleted, kept)
    }

    func testAKeptMappingNeverAbortsARestrictionBatch() throws {
        let library = try makeLibrary()
        let (deleted, kept) = try keptMapping(library, "SYNTHETIC-GONE", "SYNTHETIC-STAYS")
        try library.vault.deleteTextCredential(id: deleted, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: deleted, using: .allow)
        let changes = try library.vault.addSyncRestriction(.withdrawn(source: heldA), credentialIDs: [deleted, kept])
        XCTAssertEqual(changes.map(\.credentialID), [kept])
        XCTAssertEqual(try library.agent(kept), .unavailable)
    }

    func testAReasonNeedsABoundCredentialAndStoredReasonsAreChecked() throws {
        let library = try makeLibrary()
        let unbound = try library.create("SYNTHETIC-UNBOUND", .allowed)
        XCTAssertThrowsError(try library.vault.addSyncRestriction(.freeze, credentialIDs: [unbound])) {
            guard case VaultError.credentialNotFound = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try library.vault.removeSyncRestriction(.freeze, source: Data(), credentialIDs: [unbound]), [])
        XCTAssertEqual(try library.row(unbound), .allowed)

        // A mapping kept after its credential was deleted permanently is skipped.
        let (deleted, kept) = try keptMapping(library, "SYNTHETIC-DELETED", "SYNTHETIC-KEPT")
        try library.vault.deleteTextCredential(id: deleted, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: deleted, using: .allow)
        XCTAssertEqual(try library.boundRecords().count, 2)
        XCTAssertEqual(try library.vault.setSyncFreeze(true, libraryID: library.libraryID).map(\.credentialID), [kept])
        XCTAssertEqual(try library.agent(kept), .approval)

        let state = SyncPermissionState(base: .ask, synced: .ask, reasons: [.withdrawn(source: heldA), .freeze])
        let decoded = try SyncRecordPayload(encoded: SyncRecordPayload(permission: state).encoded())
        XCTAssertEqual(decoded.permission, state)
        XCTAssertEqual(decoded.permission?.reasons.map(\.kind), [.freeze, .withdrawn])
        // A stored freeze that claims another cap is refused, not read.
        let encoded = try SyncRecordPayload(permission: state).encoded()
        var plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var permission = try XCTUnwrap(plist["permission"] as? [String: Any])
        var reasons = try XCTUnwrap(permission["reasons"] as? [[String: Any]])
        reasons[0]["cap"] = CredentialPermission.allowed.rawValue
        permission["reasons"] = reasons
        plist["permission"] = permission
        let forged = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        XCTAssertThrowsError(try SyncRecordPayload(encoded: forged))
    }
}
