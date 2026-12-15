import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// Base permissions, the permission table, initialization on every binding and Use
/// Allow from other Macs (credential-sync spec → Permissions), on real temporary
/// libraries. A Mac in no library must behave exactly as before.
final class SyncPermissionTests: SyncPermissionTestCase {
    // MARK: A Mac in no library

    func testAMacThatNeverFoundedOrJoinedBehavesExactlyAsBefore() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let allow = try library.create("SYNTHETIC-ALLOW", .allowed)
        let ask = try library.create("SYNTHETIC-ASK", .ask)
        let hidden = try library.create("SYNTHETIC-HIDDEN", .hidden)
        XCTAssertEqual(try [allow, ask, hidden].map(library.agent), [.allowed, .approval, .unavailable])

        // Every permission change takes the chosen permission as the row's.
        for (id, permission) in [(allow, CredentialPermission.hidden), (hidden, .allowed), (ask, .allowed),
                                 (ask, .ask), (allow, .allowed)] {
            try vault.updateCredentialPermission(id: id, permission: permission, using: .allow)
            XCTAssertEqual(try library.row(id), permission)
        }
        XCTAssertEqual(try [allow, ask, hidden].map(library.agent), [.allowed, .approval, .allowed])
        try vault.updateCredentialMetadata(id: ask, name: "SYNTHETIC-ASK", usageInstructions: "synthetic",
                                           groupName: "Synthetic", permission: .allowed, expiresAt: nil, using: .allow)
        _ = try vault.updateTextCredential(id: hidden, .init(name: "SYNTHETIC-HIDDEN", value: "changed",
                                                              permission: .hidden), using: .allow)
        try vault.updateCredentialGroup(id: allow, groupName: "Synthetic", using: .allow)
        try vault.deleteCredentialGroup("Synthetic", using: .allow)
        try vault.deleteTextCredential(id: allow, using: .allow)
        try vault.restoreRecycledTextCredential(id: allow, using: .allow)
        try vault.deleteTextCredential(id: ask, using: .allow)
        try vault.permanentlyDeleteRecycledTextCredential(id: ask, using: .allow)

        XCTAssertEqual(try vault.listTextCredentials().map(\.permission), [.allowed, .hidden])
        XCTAssertEqual(try [allow, hidden].map(library.agent), [.allowed, .unavailable])
        XCTAssertEqual(try library.boundRecords(), [], "no change writes a sync row")
        XCTAssertNil(try vault.syncPermissionState(credentialID: allow))
        XCTAssertNil(library.library.keys.deviceItems[.syncAllowRemote])
        try library.store.readSyncTables { tables in
            for table in SyncTable.allCases { XCTAssertEqual(try tables.rows(table), [], table.rawValue) }
        }
    }

    // MARK: The table

    func testTheTableAppliesAndPublishesByTheSetting() {
        typealias Table = SyncPermissionTable
        for permission in CredentialPermission.allCases {
            XCTAssertEqual(Table.appliedBase(permission, allowRemote: true), permission)
        }
        XCTAssertEqual(CredentialPermission.allCases.map { Table.appliedBase($0, allowRemote: false) },
                       [.ask, .ask, .hidden])

        let state = SyncPermissionState(base: .allowed, synced: .ask)
        func published(_ change: Table.LocalChange, _ on: Bool, outbound: CredentialPermission? = nil,
                       state: SyncPermissionState? = nil) -> CredentialPermission? {
            Table.published(change, allowRemote: on, state: state, outbound: outbound)
        }
        // Local create · Hide · unhide · Allow ↔ Ask, on and off.
        XCTAssertEqual(CredentialPermission.allCases.map { published(.create($0), true) }, [.allowed, .ask, .hidden])
        XCTAssertEqual(CredentialPermission.allCases.map { published(.create($0), false) }, [.ask, .ask, .hidden])
        XCTAssertEqual([published(.hide, true), published(.hide, false)], [.hidden, .hidden])
        XCTAssertEqual([published(.unhide(.allowed), true), published(.unhide(.allowed), false)], [.allowed, .ask])
        XCTAssertEqual(published(.toggle(.allowed), true), .allowed)
        XCTAssertNil(published(.toggle(.allowed), false), "with the setting off a toggle publishes nothing")
        XCTAssertNil(published(.toggle(.ask), false))
        // A content edit or Keep This Mac's: the base, or what it replaces.
        for change in [Table.LocalChange.contentEdit, .keepThisMacs] {
            XCTAssertEqual(published(change, true, state: state), .allowed)
            XCTAssertEqual(published(change, false, state: state), .ask, "the synced permission it replaces")
            XCTAssertEqual(published(change, false, outbound: .hidden, state: state), .hidden, "the intent's outbound")
        }
        // An outstanding Hide intent makes everything this Mac publishes Hidden.
        var hiding = state
        hiding.choose(.hidden)
        hiding.applyVersion(permission: .allowed, allowRemote: true)
        XCTAssertEqual(published(.contentEdit, true, state: hiding), .hidden)
        XCTAssertEqual(published(.keepThisMacs, false, state: hiding), .hidden)
        XCTAssertEqual(hiding.publishing(.allowed), .hidden)
    }

    func testEachBindingStartsFromTheTable() {
        typealias Table = SyncPermissionTable
        func initial(_ binding: Table.Binding, _ own: CredentialPermission, _ on: Bool) -> [CredentialPermission] {
            let state = Table.initial(binding, own: own, allowRemote: on)
            XCTAssertEqual(state.reasons, [])
            XCTAssertFalse(state.hasHideIntent)
            return [state.base, state.synced]
        }
        // Founding and Start Over publish like a local create.
        XCTAssertEqual(initial(.local, .allowed, true), [.allowed, .allowed])
        XCTAssertEqual(initial(.local, .allowed, false), [.allowed, .ask], "this Mac's Allow never leaves it")
        XCTAssertEqual(initial(.local, .hidden, false), [.hidden, .hidden])
        // A merge link: the stricter is published; the base is the stricter, or with the
        // setting off Hidden if either is, otherwise this Mac's own.
        XCTAssertEqual(initial(.link(remote: .ask), .allowed, true), [.ask, .ask])
        XCTAssertEqual(initial(.link(remote: .ask), .allowed, false), [.allowed, .ask])
        XCTAssertEqual(initial(.link(remote: .hidden), .allowed, false), [.hidden, .hidden])
        XCTAssertEqual(initial(.link(remote: .allowed), .hidden, false), [.hidden, .hidden])
        XCTAssertEqual(initial(.link(remote: .allowed), .ask, false), [.ask, .ask])
        // An arrival applies as a remote version.
        XCTAssertEqual(initial(.arrival(remote: .allowed), .ask, true), [.allowed, .allowed])
        XCTAssertEqual(initial(.arrival(remote: .allowed), .ask, false), [.ask, .allowed])
        XCTAssertEqual(initial(.arrival(remote: .hidden), .ask, false), [.hidden, .hidden])
        // A restore: Ask every time, Hidden kept, in both modes.
        for on in [true, false] {
            XCTAssertEqual(initial(.restore(remote: .allowed), .allowed, on), [.ask, .ask])
            XCTAssertEqual(initial(.restore(remote: .hidden), .allowed, on), [.hidden, .hidden])
        }
    }

    // MARK: Initialization on every binding

    func testABindingWritesTheSettingFirstThenEveryRowInOneTransaction() throws {
        let library = try makeLibrary()
        let allow = try library.create("SYNTHETIC-ALLOW", .allowed)
        let linked = try library.create("SYNTHETIC-LINKED", .allowed)
        var rowsWhenWritten: Int?
        library.library.keys.afterDeviceMutation = { account in
            if account == .syncAllowRemote { rowsWhenWritten = try library.boundRecords().count }
        }
        let changes = try library.vault.initializeSyncPermissions(
            libraryID: library.libraryID, allowRemote: true,
            bindings: [.init(credentialID: allow, itemID: .random(), binding: .local),
                       .init(credentialID: linked, itemID: .random(), binding: .link(remote: .ask))])
        library.library.keys.afterDeviceMutation = nil
        XCTAssertEqual(rowsWhenWritten, 0, "the Keychain value comes before the commit that relies on it")
        XCTAssertTrue(try library.vault.syncAllowRemote(libraryID: library.libraryID).isOn)
        XCTAssertEqual(changes.filter(\.lowered).map(\.credentialID), [linked])
        XCTAssertEqual(try [allow, linked].map(library.agent), [.allowed, .approval])
        XCTAssertEqual(try library.boundRecords().map(\.kind), [1, 1])
        XCTAssertEqual(try library.state(linked), SyncPermissionState(base: .ask, synced: .ask))
    }

    func testAFailedBindingBindsNothing() throws {
        let library = try makeLibrary()
        let id = try library.create("SYNTHETIC-ALLOW", .allowed)
        library.library.keys.deviceItemFailure = CancellationError()
        XCTAssertThrowsError(try library.bind([id], allowRemote: false))
        library.library.keys.deviceItemFailure = nil
        XCTAssertEqual(try library.boundRecords(), [], "nothing commits without the setting")

        // The setting written, then the transaction fails: no row is bound.
        XCTAssertThrowsError(try library.vault.initializeSyncPermissions(
            libraryID: library.libraryID, allowRemote: false,
            bindings: [.init(credentialID: id, itemID: .random(), binding: .local),
                       .init(credentialID: "synthetic-missing", itemID: .random(), binding: .local)]))
        XCTAssertEqual(try library.vault.syncAllowRemote(libraryID: library.libraryID), .off)
        XCTAssertEqual(try library.boundRecords(), [])
        XCTAssertEqual(try library.row(id), .allowed)

        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.bind([id])) {
            guard case VaultError.managementAuthenticationRequired = $0 else { return XCTFail("\($0)") }
        }
    }

    func testABindingRefusesATakenItemOrACredentialBoundElsewhere() throws {
        let library = try makeLibrary()
        let first = try library.create("SYNTHETIC-FIRST", .allowed)
        let second = try library.create("SYNTHETIC-SECOND", .ask)
        let item = SyncID.random()
        let binding = { (id: String, item: SyncID) in
            _ = try library.vault.initializeSyncPermissions(
                libraryID: library.libraryID, allowRemote: true,
                bindings: [.init(credentialID: id, itemID: item, binding: .local)])
        }
        try binding(first, item)
        XCTAssertThrowsError(try binding(second, item), "an item bound to another credential")
        XCTAssertThrowsError(try binding(first, .random()), "a credential bound to another item")
        try library.vault.addSyncRestriction(.freeze, credentialIDs: [first])
        try binding(first, item)
        XCTAssertEqual(try library.state(first), SyncPermissionState(base: .ask, synced: .ask),
                       "the same binding again starts over from the row's permission, never wider")
        XCTAssertEqual(try library.boundRecords().map(\.credentialID), [first])
    }

    // MARK: Use Allow from other Macs

    func testTurningTheSettingOnNeedsFreshAuthenticationAndAdoptsSyncedPermissions() throws {
        let library = try makeLibrary()
        let own = try library.create("SYNTHETIC-OWN", .allowed)
        let remote = try library.create("SYNTHETIC-REMOTE", .ask)
        try library.bind([own, remote], allowRemote: false)
        try library.applyRemote(remote, .allowed, allowRemote: false)
        XCTAssertEqual(try [own, remote].map(library.agent), [.allowed, .approval],
                       "with the setting off, this Mac keeps its own Allow and ignores the synced one")

        let reasons = AuthenticationReasons()
        let denying = ManagementAuthenticator { reasons.append($0); return false }
        XCTAssertThrowsError(try library.vault.turnOnSyncAllowRemote(libraryID: library.libraryID, frozen: false,
                                                                    using: denying))
        XCTAssertEqual(reasons.values, [SyncPermissionCopy.turnOnReason])
        XCTAssertEqual(try library.vault.syncAllowRemote(libraryID: library.libraryID), .off)
        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.vault.turnOnSyncAllowRemote(libraryID: library.libraryID, frozen: false,
                                                                    using: .allow))
        XCTAssertEqual(try [own, remote].map(library.agent), [.allowed, .approval], "nothing changed")

        try library.vault.beginManagementSession(using: .allow)
        var basesWhenWritten: [CredentialPermission] = []
        library.library.keys.afterDeviceMutation = { account in
            if account == .syncAllowRemote { basesWhenWritten = try [own, remote].map { try library.state($0).base } }
        }
        try library.vault.turnOnSyncAllowRemote(libraryID: library.libraryID, frozen: true, using: .allow)
        library.library.keys.afterDeviceMutation = nil
        XCTAssertEqual(basesWhenWritten, [.allowed, .ask], "the Keychain value comes first")
        XCTAssertEqual(try [own, remote].map { try library.state($0).base }, [.ask, .allowed],
                       "each base becomes its applied version's synced permission")
        XCTAssertEqual(try [own, remote].map(library.agent), [.approval, .approval], "frozen: Ask every time")
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try [own, remote].map(library.agent), [.approval, .allowed])
    }

    func testTurningTheSettingOffKeepsCurrentPermissions() throws {
        let library = try makeLibrary()
        let id = try library.create("SYNTHETIC-SYNCED-ALLOW", .ask)
        try library.bind([id])
        try library.applyRemote(id, .allowed)
        XCTAssertEqual(try library.agent(id), .allowed)
        try library.vault.turnOffSyncAllowRemote(libraryID: library.libraryID, frozen: false)
        XCTAssertEqual(try library.vault.syncAllowRemote(libraryID: library.libraryID), .off)
        XCTAssertEqual(try library.agent(id), .allowed, "the current permission becomes this Mac's own")
        try library.applyRemote(id, .allowed, allowRemote: false)
        XCTAssertEqual(try library.agent(id), .approval, "any later remote version resets that Allow")

        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.vault.turnOffSyncAllowRemote(libraryID: library.libraryID, frozen: false))
    }

    func testTurningTheSettingOffWhileFrozenLowersAllowBasesBeforeTheFreezeLifts() throws {
        let library = try makeLibrary()
        let allow = try library.create("SYNTHETIC-ALLOW", .allowed)
        let hidden = try library.create("SYNTHETIC-HIDDEN", .hidden)
        try library.bind([allow, hidden])
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        let pending = try library.pendingApproval(allow, "frozen-read")

        var whenWritten: SyncPermissionState?
        library.library.keys.afterDeviceMutation = { account in
            if account == .syncAllowRemote { whenWritten = try library.state(allow) }
        }
        try library.vault.turnOffSyncAllowRemote(libraryID: library.libraryID, frozen: true)
        library.library.keys.afterDeviceMutation = nil
        XCTAssertEqual(whenWritten?.base, .ask, "the Allow base is lowered first")
        XCTAssertEqual(whenWritten?.contains(.freeze), true, "and the freeze lifts only after the setting reads off")
        XCTAssertEqual(try library.state(allow), SyncPermissionState(base: .ask, synced: .allowed))
        XCTAssertEqual(try [allow, hidden].map(library.agent), [.approval, .unavailable],
                       "the Mac keeps its current permissions")
        XCTAssertEqual(try library.status(pending), .pending, "nothing was lowered, so nothing ends")
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(allow), .approval, "the thaw brings no Allow back")
    }

    func testAFailedTurnOffLeavesAStateAtLeastAsStrict() throws {
        let library = try makeLibrary()
        let id = try library.create("SYNTHETIC-ALLOW", .allowed)
        try library.bind([id])
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        library.library.keys.deviceItemFailure = CancellationError()
        XCTAssertThrowsError(try library.vault.turnOffSyncAllowRemote(libraryID: library.libraryID, frozen: true))
        library.library.keys.deviceItemFailure = nil
        XCTAssertTrue(try library.vault.syncAllowRemote(libraryID: library.libraryID).isOn)
        XCTAssertEqual(try library.state(id).reasons, [.freeze], "still frozen with the setting on")
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .approval, "the lowered base stays")
    }
}
