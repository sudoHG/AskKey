import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// Local changes to a bound credential (credential-sync spec → Permissions → Under a
/// reason and Explicit Hide): a permission change sets the base, a Hide records the
/// Hide intent, and while a hold, conflict or collision is open the credential takes
/// only Hide, except edits to a local-only conflict's revision.
final class SyncPermissionLocalChangeTests: SyncPermissionTestCase {
    private let source = Data(repeating: 0xC3, count: 32)

    func testALocalPermissionChangeSetsTheBaseAndAFreezeDefersOnlyAnAllow() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let id = try library.create("SYNTHETIC-TOGGLE", .allowed)
        try library.bind([id])
        try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try library.state(id).base, .ask)

        try vault.setSyncFreeze(true, libraryID: library.libraryID)
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try library.state(id).base, .allowed)
        XCTAssertEqual(try library.row(id), .ask, "during a freeze an Allow takes effect at the thaw")
        XCTAssertEqual(try vault.listTextCredentials().first?.permission, .ask, "the App shows the stored row")
        let edited = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-TOGGLE", value: "edited",
                                                                   permission: .ask), using: .allow)
        XCTAssertEqual(edited.permission, .ask)
        XCTAssertEqual(try library.state(id).base, .allowed, "saving the shown permission keeps the base")
        try vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .allowed)

        try vault.setSyncFreeze(true, libraryID: library.libraryID)
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try library.agent(id), .unavailable, "a Hide takes effect at once")
        try vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .unavailable)
    }

    func testAnExplicitChoiceOfTheShownPermissionSetsTheBase() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let id = try library.create("SYNTHETIC-CHOICE", .allowed)
        try library.bind([id])
        try vault.setSyncFreeze(true, libraryID: library.libraryID)
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try library.state(id).base, .allowed)
        try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try library.state(id).base, .ask, "selecting the Ask every time the freeze shows is a choice")
        try vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.agent(id), .approval, "so the thaw gives Ask every time")
    }

    func testAWriteThatIsNotAChoiceNeverRecordsAHide() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let id = try library.create("SYNTHETIC-CAPPED", .ask)
        try library.bind([id])
        let localOnly = Data(repeating: 0xD5, count: 32)
        try vault.addSyncRestriction(.conflict(source: localOnly, cap: .hidden, isLocalOnly: true), credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .hidden)

        try vault.updateCredentialGroup(id: id, groupName: nil, using: .allow)
        try vault.updateCredentialMetadata(id: id, name: "SYNTHETIC-CAPPED", usageInstructions: "", groupName: nil,
                                           permission: .hidden, expiresAt: nil, using: .allow)
        XCTAssertEqual(try library.state(id), SyncPermissionState(
            base: .ask, synced: .ask, reasons: [.conflict(source: localOnly, cap: .hidden, isLocalOnly: true)]),
            "a no-op group write or editor save keeps the base and records no intent")

        try vault.addSyncRestriction(.collision(source: source, cap: .hidden), credentialIDs: [id])
        assertRefused(try vault.updateCredentialGroup(id: id, groupName: nil, using: .allow), "no-op group write")
        XCTAssertFalse(try library.state(id).hasHideIntent)
        try vault.removeSyncRestriction(.collision, source: source, credentialIDs: [id])
        try vault.removeSyncRestriction(.conflict, source: localOnly, credentialIDs: [id])
        XCTAssertEqual(try library.agent(id), .approval)
    }

    func testAPurgeSkipsCredentialsAwaitingADecisionAndKeepsTheirClocks() throws {
        let longAgo = Date(timeIntervalSince1970: 1_000_000_000)
        // Each entry point gets its own library and batch: free, unbound, held, local-only and
        // unreadable. Binding stores the library binding, after which a new credential is bound when
        // it is created, so each batch is created before its binding.
        for round in 0..<2 {
            let library = try makeLibrary()
            let vault = library.vault, store = try library.store
            // On a member neither entry point purges; each leaves it to the purge after a fetch.
            let purge: () throws -> [String] = {
                let removed = round == 0 ? try vault.purgeRecycledTextCredentials(olderThan: Date(), using: .allow)
                    : try vault.purgeExpiredRecycledCredentials()
                XCTAssertEqual(removed, [], "round \(round)")
                return try vault.purgeExpiredRecycledCredentials(afterFetchUnder: library.fetchPermit)
            }
            let ids = try ["FREE", "UNBOUND", "HELD", "LOCAL-ONLY", "UNREADABLE"].map {
                try library.create("SYNTHETIC-\(round)-\($0)", .ask)
            }
            try library.bind(ids.filter { $0 != ids[1] })
            for id in ids { try vault.deleteTextCredential(id: id, using: .allow) }
            try store.writeSyncTables { tables in
                for id in ids { try tables.startRecycleClock(credentialID: id, at: longAgo) }
            }
            try vault.addSyncRestriction(.withdrawn(source: source), credentialIDs: [ids[2]])
            try vault.addSyncRestriction(.conflict(source: source, cap: .ask, isLocalOnly: true), credentialIDs: [ids[3]])
            try store.db.write {
                try $0.execute(sql: #"UPDATE "sync_records" SET "sealed" = x'00' WHERE "credential_id" = ?"#,
                               arguments: [ids[4]])
            }

            // T8a: a local-only conflict refuses a permanent deletion too, a purge's included.
            XCTAssertEqual(Set(try purge()), Set([ids[0], ids[1]]), "round \(round)")
            XCTAssertEqual(Set(try vault.listRecycledTextCredentials().map(\.id)), Set([ids[2], ids[3], ids[4]]),
                           "round \(round)")
            try store.readSyncTables { tables in
                XCTAssertNotNil(try tables.recycleClock(credentialID: ids[2]), "a skipped credential keeps its clock")
                XCTAssertNotNil(try tables.recycleClock(credentialID: ids[4]))
                XCTAssertNil(try tables.recycleClock(credentialID: ids[0]))
            }
            try store.writeSyncTables { tables in
                for id in [ids[2], ids[4]] { _ = try tables.delete(.records, where: ["credential_id": id]) }
            }
            try vault.permanentlyDeleteRecycledTextCredential(id: ids[2], using: .allow)
            try vault.permanentlyDeleteRecycledTextCredential(id: ids[4], using: .allow)
        }
    }

    func testAFreezeAloneLimitsNoChange() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let id = try library.create("SYNTHETIC-FROZEN", .ask)
        try library.bind([id])
        try vault.setSyncFreeze(true, libraryID: library.libraryID)
        try vault.updateCredentialMetadata(id: id, name: "SYNTHETIC-FROZEN", usageInstructions: "synthetic",
                                           groupName: "Synthetic", permission: .ask, expiresAt: nil, using: .allow)
        try vault.deleteTextCredential(id: id, using: .allow)
        try vault.restoreRecycledTextCredential(id: id, using: .allow)
        XCTAssertEqual(try library.state(id).reasons, [.freeze])
    }

    // MARK: The Hide intent

    func testTheHideIntentHoldsThroughKeepTheOthersTogglesAndARemoteReplacement() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let id = try library.create("SYNTHETIC-HIDE", .allowed)
        try library.bind([id])
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertTrue(try library.state(id).hasHideIntent)

        // Keep the Other's sets the base to that version's permission; the row stays Hidden.
        try library.applyRemote(id, .allowed)
        XCTAssertEqual(try library.state(id).base, .allowed)
        XCTAssertEqual(try library.agent(id), .unavailable)
        XCTAssertTrue(try library.state(id).needsHiddenPublished(over: .allowed), "Hidden is published over it")
        XCTAssertEqual(try library.state(id).publishing(.allowed), .hidden)
        // Both toggles leave the row Hidden.
        try vault.turnOffSyncAllowRemote(libraryID: library.libraryID, frozen: false)
        try vault.turnOnSyncAllowRemote(libraryID: library.libraryID, frozen: false, using: .allow)
        XCTAssertEqual(try library.agent(id), .unavailable)
        // A remote replacement without Hidden, and a conflict carrying Allow, change nothing.
        try library.applyRemote(id, .ask)
        try vault.addSyncRestriction(.conflict(source: source, cap: .allowed), credentialIDs: [id])
        XCTAssertEqual(try library.row(id), .hidden)
        try vault.removeSyncRestriction(.conflict, source: source, credentialIDs: [id])

        // The person unhides here: the intent ends and the chosen permission is the base.
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertFalse(try library.state(id).hasHideIntent)
        XCTAssertEqual(try library.agent(id), .allowed)
    }

    func testTheHideIntentIsFulfilledOnlyByAConfirmedHiddenVersionWithNothingOpen() throws {
        var state = SyncPermissionState(base: .allowed, synced: .allowed)
        state.choose(.hidden)
        state.applyVersion(permission: .allowed, allowRemote: true)
        XCTAssertFalse(state.fulfillHideIntent(confirmedCurrent: .allowed))
        state.add(.conflict(source: source, cap: .ask))
        XCTAssertFalse(state.fulfillHideIntent(confirmedCurrent: .hidden), "not while a conflict is open")
        state.remove(.conflict, source: source)
        state.add(.freeze)
        XCTAssertTrue(state.fulfillHideIntent(confirmedCurrent: .hidden), "a freeze is no conflict, hold or collision")
        XCTAssertFalse(state.hasHideIntent)
        XCTAssertEqual([state.base, state.synced, state.effective], [.hidden, .hidden, .hidden],
                       "the fulfilled Hide stays in the row")
        XCTAssertFalse(state.fulfillHideIntent(confirmedCurrent: .hidden))
    }

    // MARK: Limits while a hold, conflict or collision is open

    func testWhileAHoldConflictOrCollisionIsOpenOnlyAHideIsTaken() throws {
        for reason in [SyncRestrictionReason.withdrawn(source: source), .conflict(source: source, cap: .ask),
                       .collision(source: source, cap: .ask)] {
            let library = try makeLibrary()
            let vault = library.vault
            let id = try library.create("SYNTHETIC-OPEN", .ask)
            let recycled = try library.create("SYNTHETIC-RECYCLED", .ask)
            try vault.updateCredentialGroup(id: id, groupName: "Synthetic", using: .allow)
            try vault.deleteTextCredential(id: recycled, using: .allow)
            try library.bind([id, recycled])
            try vault.addSyncRestriction(reason, credentialIDs: [id, recycled])
            let name = "\(reason.kind)"

            assertRefused(try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow), name)
            assertRefused(_ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-OPEN", value: "edit",
                                                                           permission: .ask), using: .allow), name)
            assertRefused(try vault.updateCredentialMetadata(id: id, name: "SYNTHETIC-OPEN", usageInstructions: "changed",
                                                             groupName: "Synthetic", permission: .hidden,
                                                             expiresAt: nil, using: .allow),
                          "\(name): a Hide never carries a content change")
            assertRefused(try vault.updateCredentialGroup(id: id, groupName: nil, using: .allow), name)
            assertRefused(try vault.deleteCredentialGroup("Synthetic", using: .allow), name)
            assertRefused(try vault.deleteTextCredential(id: id, using: .allow), name)
            assertRefused(try vault.restoreRecycledTextCredential(id: recycled, using: .allow), name)
            assertRefused(try vault.permanentlyDeleteRecycledTextCredential(id: recycled, using: .allow), name)
            XCTAssertEqual(try vault.listRecycledTextCredentials().map(\.id), [recycled], name)
            XCTAssertEqual(try library.state(id).base, .ask, name)

            if reason.kind == .withdrawn {
                // The inspector's Hide, on a row the hold already hides.
                try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            } else {
                // An editor save that changes the permission to Hidden and nothing else.
                try vault.updateCredentialMetadata(id: id, name: "SYNTHETIC-OPEN", usageInstructions: "",
                                                   groupName: "Synthetic", permission: .hidden, expiresAt: nil,
                                                   using: .allow)
            }
            XCTAssertEqual(try library.agent(id), .unavailable, name)
            XCTAssertTrue(try library.state(id).hasHideIntent, name)
            assertRefused(try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow),
                          "\(name): no unhide while it is open")

            try vault.removeSyncRestriction(reason.kind, source: source, credentialIDs: [id, recycled])
            try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
            try vault.restoreRecycledTextCredential(id: recycled, using: .allow)
            XCTAssertEqual(try library.agent(id), .approval, name)
        }
    }

    func testALocalOnlyConflictTakesEditsToThisMacsRevisionAndKeepsItsReason() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let id = try library.create("SYNTHETIC-LOCAL-ONLY", .allowed)
        try library.bind([id])
        let reason = SyncRestrictionReason.conflict(source: source, cap: .ask, isLocalOnly: true)
        try vault.addSyncRestriction(reason, credentialIDs: [id])
        XCTAssertEqual(try library.agent(id), .approval)

        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LOCAL-ONLY", value: "smaller",
                                                          permission: .ask), using: .allow)
        try vault.updateCredentialGroup(id: id, groupName: "Synthetic", using: .allow)
        XCTAssertEqual(try library.state(id).reasons, [reason], "the edit keeps the conflict")
        XCTAssertEqual(try library.state(id).base, .allowed, "and the shown permission keeps the base")

        // A published conflict on the same credential limits it again.
        try vault.addSyncRestriction(.conflict(source: Data(repeating: 0xD4, count: 32), cap: .ask),
                                     credentialIDs: [id])
        assertRefused(try vault.updateCredentialGroup(id: id, groupName: nil, using: .allow), "published conflict")
    }

    // MARK: Agent writes

    /// Agent writes are local changes too: while a hold, conflict or collision is open,
    /// an approved agent write is refused as the credential being unavailable.
    /// The agent write actions this suite requests: a value change and an organization.
    private func agentWrite(_ operationID: String, organize: Bool) -> AgentTextWriteRequest {
        AgentTextWriteRequest(operationID: operationID, action: organize
            ? .organize([.createGroup("Synthetic"), .move(credential: "SYNTHETIC-AGENT", group: "Synthetic")])
            : .modify(name: "SYNTHETIC-AGENT", value: operationID))
    }

    private func approve(_ vault: Vault, _ request: AgentTextWriteRequest) throws -> AgentTextWriteSubmission {
        guard case let .submitted(ticket) = try vault.requestAgentTextWrite(request) else {
            throw VaultError.credentialUnavailable
        }
        _ = try vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .once)
        return ticket
    }

    func testAnAgentWriteIsRefusedBeforeItRequestsApprovalWhileADecisionIsOpen() throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let vault = library.vault
        let id = try library.create("SYNTHETIC-AGENT", .ask)
        try library.bind([id])
        try vault.addSyncRestriction(.collision(source: source, cap: .ask), credentialIDs: [id])
        for organize in [false, true] {
            assertRefused(_ = try vault.requestAgentTextWrite(agentWrite("synthetic-open-\(organize)", organize: organize)),
                          "organize \(organize)", as: .credentialUnavailable)
        }
        XCTAssertEqual(vault.approvalRequests.pendingRequests().count, 0, "no approval is asked for")

        try vault.removeSyncRestriction(.collision, source: source, credentialIDs: [id])
        for organize in [false, true] {
            let request = agentWrite("synthetic-closed-\(organize)", organize: organize)
            let ticket = try approve(vault, request)
            _ = try vault.commitAgentTextWrite(request, requestID: ticket.requestID, capability: ticket.capability)
        }
        let changed = try vault.revealTextCredential(id: id, using: .allow)
        XCTAssertEqual([changed.value, changed.groupName], ["synthetic-closed-false", "Synthetic"])
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .ask, synced: .ask),
                       "an agent write never changes the permission")
    }

    /// A decision that opens after approval still refuses the commit in its transaction. It
    /// ends that write alone: unlike expiry, other requests for the credential survive.
    func testADecisionOpenedAfterApprovalRefusesOnlyThatWrite() throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let vault = library.vault
        let id = try library.create("SYNTHETIC-AGENT", .ask)
        try library.bind([id])
        for organize in [false, true] {
            let request = agentWrite("synthetic-late-\(organize)", organize: organize)
            let ticket = try approve(vault, request)
            let unrelated = try library.pendingApproval(id, "synthetic-read-\(organize)")
            try vault.addSyncRestriction(.collision(source: source, cap: .ask), credentialIDs: [id])
            assertRefused(_ = try vault.commitAgentTextWrite(request, requestID: ticket.requestID,
                                                             capability: ticket.capability),
                          "organize \(organize)", as: .credentialUnavailable)
            XCTAssertEqual(try vault.approvalRequests.status(requestID: ticket.requestID, capability: ticket.capability),
                           .cancelled, "the refused write ends")
            XCTAssertEqual(try library.status(unrelated), .pending, "organize \(organize): an unrelated approval survives")
            try vault.removeSyncRestriction(.collision, source: source, credentialIDs: [id])
        }
        let unchanged = try vault.revealTextCredential(id: id, using: .allow)
        XCTAssertEqual([unchanged.value, unchanged.groupName], ["synthetic-SYNTHETIC-AGENT", nil])
    }
}
