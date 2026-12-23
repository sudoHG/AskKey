import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import Foundation
import XCTest
@testable import AskKeyVault

/// Outbound capture, one test per change path (credential-sync spec → Sending → Local changes): each
/// local change on a member records its item's intent in the transaction that writes it, checked
/// through the pending intents and the versions a build signs. A Mac in no library, and an apply,
/// record nothing. Synthetic values only.
final class SyncOutboundCaptureTests: SyncOutboundTestCase {
    func testAMacInNoLibraryRecordsNothingAndAnApplyRecordsNothing() async throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let vault = library.vault
        var id = ""
        let steps: [(String, () throws -> Void)] = [
            ("create", { id = try library.create("SYNTHETIC-LOCAL", .allowed) }),
            ("permission", { try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow) }),
            ("edit", { _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LOCAL", value: "synthetic-two"),
                                                          using: .allow) }),
            ("group create", { try vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow) }),
            ("group assignment", { try vault.updateCredentialGroup(id: id, groupName: "SYNTHETIC-TEAM", using: .allow) }),
            ("group delete", { try vault.deleteCredentialGroup("SYNTHETIC-TEAM", using: .allow) }),
            ("recycle", { try vault.deleteTextCredential(id: id, using: .allow) }),
            ("restore", { try vault.restoreRecycledTextCredential(id: id, using: .allow) }),
            ("agent create", { try self.agentCommit(vault, .create(name: "SYNTHETIC-AGENT", value: "synthetic")) }),
            ("agent organize", { try self.agentCommit(vault, .organize([.createGroup("SYNTHETIC-AGENTS")])) }),
            ("delete for good", {
                try vault.deleteTextCredential(id: id, using: .allow)
                try vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
            }),
            ("purge", { _ = try vault.purgeExpiredRecycledCredentials() }),
        ]
        for (name, step) in steps {
            try step()
            XCTAssertEqual(try intents(library), [], "\(name): a Mac in no library records nothing")
            XCTAssertEqual(try library.boundRecords(), [], "\(name): nothing is bound")
            XCTAssertNil(try library.store.readSyncTables { try $0.state(.binding) })
        }

        let (member, memberMacs) = try await makeMember()
        try receive(member, memberMacs, try memberMacs.item("B", Macs.id("remote"), ["B": 1],
                                                            content: Macs.credential("SYNTHETIC-REMOTE")))
        XCTAssertEqual(try intents(member), [])
        try receive(member, memberMacs, try group(memberMacs, "B", Macs.id("team"), ["B": 1], "SYNTHETIC-TEAM"))
        XCTAssertEqual(try intents(member), [])
        try receive(member, memberMacs, try memberMacs.item("B", Macs.id("remote"), ["B": 2], content: nil))
        XCTAssertEqual(try intents(member), [], "nothing sync writes echoes back")
    }

    func testCreatingACredentialBindsItToANewItemAndQueuesItsCreate() async throws {
        for allowRemote in [true, false] {
            let (library, macs) = try await makeMember(allowRemote: allowRemote)
            let allowed = try library.create("SYNTHETIC-ALLOWED", .allowed)
            let hidden = try library.create("SYNTHETIC-HIDDEN", .hidden)
            let bundle = try library.vault.createBundleCredential(.init(name: "SYNTHETIC-BUNDLE", components: [
                .init(name: "token", value: .text("synthetic-token"), delivery: .environmentVariable("SYNTHETIC_TOKEN"))]),
                using: .allow).id
            let file = try library.vault.createFileCredential(.init(
                name: "SYNTHETIC-FILE", snapshot: try FileImport.FrozenFile(originalFilename: "synthetic.pem",
                                                                           bytes: Data("synthetic-file".utf8))),
                using: .allow).id

            let create = try intent(library, credential: allowed)
            XCTAssertEqual(create.action, .create)
            XCTAssertNil(create.base, "a new item has no base")
            XCTAssertEqual(try object(create.revision).name, "SYNTHETIC-ALLOWED")
            XCTAssertEqual(create.permission, allowRemote ? .allowed : .ask, "a local create, by the table")
            XCTAssertEqual(try intent(library, credential: hidden).permission, .hidden)
            XCTAssertEqual(try object(intent(library, credential: bundle).revision).components.map(\.name), ["token"])
            XCTAssertEqual(try object(intent(library, credential: file).revision).payloadKind, .file)
            XCTAssertEqual(try library.state(allowed), SyncPermissionState(base: .allowed, synced: allowRemote ? .allowed : .ask))
            XCTAssertEqual(try library.agent(allowed), .allowed, "the Mac's own permission is unchanged")

            // The built create is what another Mac applies.
            let built = try build(library, macs)
            XCTAssertEqual(built.count, 4)
            XCTAssertEqual(try intents(library), [], "building clears each intent")
            let other = try makeLibrary()
            try other.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
            let outcomes = try other.vault.applySyncItems(built.map(arrival), context: macs.context())
            XCTAssertEqual(outcomes, [.applied, .applied, .applied, .applied])
            XCTAssertEqual(Set(try other.vault.listTextCredentials().map(\.name)),
                           ["SYNTHETIC-ALLOWED", "SYNTHETIC-HIDDEN", "SYNTHETIC-BUNDLE", "SYNTHETIC-FILE"])
        }
    }

    func testACredentialCreatedWhileFrozenTakesTheFreeze() async throws {
        let (library, macs) = try await makeMember()
        _ = try remoteCredential(library, macs, "SYNTHETIC-BOUND")
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        let created = try library.vault.createTextCredential(.init(name: "SYNTHETIC-NEW", value: "synthetic",
                                                                   permission: .allowed), using: .allow)
        XCTAssertEqual(created.permission, .ask, "the freeze caps Allow on every bound row, and the App sees it")
        XCTAssertEqual(try intent(library, credential: created.id).permission, .allowed, "the person's choice is published")
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(created.id), .allowed)
    }

    func testManagementWritesKeepTheAppliedBaseAndReplaceTheRevision() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-EDITED")
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        var pending = try intent(library, credential: id)
        XCTAssertEqual(pending.action, .update)
        XCTAssertEqual(pending.base?.digest, remote.version.digest.rawValue, "the applied version is the base")
        XCTAssertNil(pending.revision, "a permission change carries no content")
        XCTAssertEqual(pending.permission, .allowed)

        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-EDITED", value: "synthetic-new",
                                                         privateNotes: "synthetic notes", permission: .allowed),
                                           using: .allow)
        try vault.updateCredentialGroup(id: id, groupName: "SYNTHETIC-GROUP", using: .allow)
        try vault.updateCredentialMetadata(id: id, name: "SYNTHETIC-RENAMED", usageInstructions: "synthetic use",
                                           groupName: "SYNTHETIC-GROUP", permission: .allowed, expiresAt: nil, using: .allow)
        pending = try intent(library, credential: id)
        XCTAssertEqual(pending.base?.digest, remote.version.digest.rawValue, "a later change keeps the base")
        let revision = try object(pending.revision)
        XCTAssertEqual([revision.name, revision.privateNotes, revision.usageInstructions, revision.groupName],
                       ["SYNTHETIC-RENAMED", "synthetic notes", "synthetic use", "SYNTHETIC-GROUP"])
        XCTAssertEqual(revision.components.first?.value, .text("synthetic-new"))

        // An imported bundle's replacement is a content change too.
        let bundle = try vault.createBundleCredential(.init(name: "SYNTHETIC-IMPORTED", components: [
            .init(name: "token", value: .text("synthetic-old"), delivery: .none)]), using: .allow).id
        try confirm(library, try build(library, macs))
        _ = try vault.replaceImportedBundleCredential(id: bundle, components: [
            .init(name: "token", value: .text("synthetic-replaced"), delivery: .none)], using: .allow)
        let replaced = try intent(library, credential: bundle)
        XCTAssertEqual(replaced.action, .update, "the confirmed create is the base")
        XCTAssertEqual(try object(replaced.revision).components.first?.value, .text("synthetic-replaced"))
    }

    func testRecycleRestoreAndPermanentDeleteCaptureTheirIntents() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-BIN")
        try vault.deleteTextCredential(id: id, using: .allow)
        XCTAssertNotNil(try intent(library, credential: id).recycledAt, "a recycle publishes the recycle state")
        try vault.restoreRecycledTextCredential(id: id, using: .allow)
        XCTAssertEqual(try intents(library), [], "restored, it is back to its base")
        try vault.deleteTextCredential(id: id, using: .allow)
        try vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        let deletion = try intent(library, credential: id)
        XCTAssertEqual(deletion.action, .delete)
        XCTAssertEqual(deletion.base?.digest, remote.version.digest.rawValue)
        XCTAssertEqual(try vault.syncTombstonesOwed(), [remote.version.itemID])

        let built = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(built.contentFormat, SyncItemVersion.tombstoneFormat)
        XCTAssertEqual(built.vector.compare(remote.version.vector), .dominates)
        try confirm(library, [built])
        XCTAssertEqual(try vault.syncTombstonesOwed(), [], "the item holds its tombstone")
    }

    func testThePurgesTombstoneIsCapturedAsAnIntent() async throws {
        let clock = ManualDeviceClock()
        let (library, macs) = try await makeMember(now: clock.now)
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-PURGED")
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try advance(clock, library, by: 31 * 24 * 60 * 60)
        XCTAssertEqual(try library.vault.purgeExpiredRecycledCredentials(afterFetchUnder: macs.permit), [id])
        let deletion = try intent(library, credential: id)
        XCTAssertEqual(deletion.action, .delete)
        XCTAssertEqual(deletion.base?.digest, remote.version.digest.rawValue)
    }

    /// Fable R1-5 (#457): an item never published owes no tombstone.
    func testAnUnbuiltCreateAndItsDeleteCancelOut() async throws {
        let (library, macs) = try await makeMember()
        let id = try library.create("SYNTHETIC-BRIEF", .ask)
        let itemID = try itemID(of: try intent(library, credential: id))
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        XCTAssertEqual(try intents(library), [])
        XCTAssertNil(try record(library, itemID), "nothing remains of an item never published")
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [])
        XCTAssertEqual(try build(library, macs), [])
    }

    /// The #457 handover: a restore as a new item publishes its create, by the setting read here.
    func testARestoreAsANewItemPublishesItsCreate() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-BACK", permission: .allowed)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: nil)),
                       [.applied])
        try library.vault.restoreRecycledTextCredential(id: id, using: .allow)
        let create = try intent(library, credential: id)
        XCTAssertEqual(create.action, .create)
        XCTAssertNotEqual(try itemID(of: create), remote.version.itemID, "a new item")
        XCTAssertEqual(create.permission, .allowed, "Use Allow from other Macs is on here")
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .allowed, synced: .allowed))
        XCTAssertEqual(try record(library, remote.version.itemID)?.payload.deleted, true, "the old item keeps its tombstone")
    }

    func testGroupsCreatedAndDeletedHereCaptureGroupAndCredentialIntents() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        try vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        let group = try XCTUnwrap(try intents(library).first { $0.kind == SyncItemKind.group.rawValue })
        XCTAssertEqual(try groupObject(group.revision).name, "SYNTHETIC-TEAM")
        XCTAssertEqual(try record(library, try itemID(of: group))?.payload.createdHere, true)
        let id = try library.create("SYNTHETIC-MEMBER", .ask)
        try vault.updateCredentialGroup(id: id, groupName: "SYNTHETIC-TEAM", using: .allow)
        try confirm(library, try build(library, macs))

        try vault.deleteCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        let removal = try XCTUnwrap(try intents(library).first { $0.kind == SyncItemKind.group.rawValue })
        XCTAssertEqual(try groupObject(removal.revision).present, false, "a deletion publishes present false")
        XCTAssertNil(try object(intent(library, credential: id).revision).groupName, "each ungrouped credential")

        // A group created and deleted before any build leaves nothing.
        try vault.createCredentialGroup("SYNTHETIC-BRIEF", using: .allow)
        try vault.deleteCredentialGroup("SYNTHETIC-BRIEF", using: .allow)
        XCTAssertEqual(try intents(library).filter { $0.kind == SyncItemKind.group.rawValue }.count, 1)
    }

    func testAgentWritesCaptureTheirCreateModifyAndRecycle() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        let created = try agentCommit(vault, .createBundle(name: "SYNTHETIC-AGENT", components: [
            .init(name: "token", value: .text("synthetic-one"), delivery: .none)], group: "SYNTHETIC-AGENTS"))
        let create = try intent(library, credential: created.credentialID)
        XCTAssertEqual(create.action, .create)
        XCTAssertEqual(create.permission, .ask, "an agent creates at Ask every time")
        XCTAssertTrue(try intents(library).contains { try $0.kind == SyncItemKind.group.rawValue
            && groupObject($0.revision).name == "SYNTHETIC-AGENTS" }, "the group the write created")
        try confirm(library, try build(library, macs))

        try agentCommit(vault, .modifyBundle(name: "SYNTHETIC-AGENT", changes: [
            .upsert(.init(name: "token", value: .text("synthetic-two"), delivery: .none))]))
        XCTAssertEqual(try object(intent(library, credential: created.credentialID).revision).components.first?.value,
                       .text("synthetic-two"))
        try agentCommit(vault, .delete(name: "SYNTHETIC-AGENT"))
        XCTAssertNotNil(try intent(library, credential: created.credentialID).recycledAt, "an agent delete recycles")
    }

    /// Astra R1-6 (#457): a group an agent creates here is an item created here, so it reaches agents
    /// while empty even when a remote group has the name, and outlives that group's removal.
    func testAgentOrganizationCapturesItsGroupsAndMoves() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        let remote = Macs.id("remote team")
        try receive(library, macs, try macs.item("B", remote, ["B": 1], kind: .group,
                                                 content: Data(#"{"name":"SYNTHETIC-TEAM","present":true}"#.utf8)))
        XCTAssertEqual(try vault.brokerCredentialGroups(), [], "a remote-only group with no visible member")
        try agentCommit(vault, .organize([.createGroup("SYNTHETIC-TEAM")]))
        XCTAssertEqual(try vault.brokerCredentialGroups(), ["SYNTHETIC-TEAM"], "created here, so visible while empty")
        try receive(library, macs, try macs.item("B", remote, ["B": 2], kind: .group,
                                                 content: Data(#"{"name":"SYNTHETIC-TEAM","present":false}"#.utf8)))
        XCTAssertEqual(try vault.listCredentialGroups(), ["SYNTHETIC-TEAM"], "removing the remote group keeps this one")

        let id = try library.create("SYNTHETIC-MOVED", .ask)
        try confirm(library, try build(library, macs))
        try agentCommit(vault, .organize([.move(credential: "SYNTHETIC-MOVED", group: "SYNTHETIC-TEAM"),
                                          .renameGroup(from: "SYNTHETIC-TEAM", to: "SYNTHETIC-CREW")]))
        XCTAssertEqual(try object(intent(library, credential: id).revision).groupName, "SYNTHETIC-CREW")
        let groups = try intents(library).filter { $0.kind == SyncItemKind.group.rawValue }
            .map { try groupObject($0.revision) }
        XCTAssertEqual(groups.map(\.name).sorted(), ["SYNTHETIC-CREW", "SYNTHETIC-TEAM"])
        XCTAssertEqual(groups.first { $0.name == "SYNTHETIC-TEAM" }?.present, false, "the old name is removed")
        try agentCommit(vault, .organize([.deleteGroup("SYNTHETIC-CREW")]))
        XCTAssertTrue(try intents(library).allSatisfy { $0.credentialID != id }, "ungrouped, it is back to its base")
    }

    func testBackupImportCapturesEachNewCredentialAndGroup() async throws {
        let source = try makeLibrary()
        _ = try source.vault.createTextCredential(.init(name: "SYNTHETIC-IMPORTED", value: "synthetic", groupName: "SYNTHETIC-KEPT",
                                                        permission: .allowed), using: .allow)
        try source.vault.createCredentialGroup("SYNTHETIC-EMPTY", using: .allow)
        let backup = try source.vault.exportBackup(using: .allow)
        let (library, _) = try await makeMember()
        let plan = try library.vault.planBackupImport(backup.fileBytes, recoveryKey: backup.recoveryKey.groupedText,
                                                      renameSuffix: backupRenameSuffix)
        _ = try library.vault.commitBackupImport(plan, using: .allow)
        let id = try XCTUnwrap(try library.vault.listTextCredentials().first?.id)
        let create = try intent(library, credential: id)
        XCTAssertEqual(create.action, .create)
        XCTAssertEqual(create.permission, .ask, "an import lowers Allow to Ask every time")
        XCTAssertEqual(try object(create.revision).groupName, "SYNTHETIC-KEPT", "a group with members comes with them")
        let groups = try intents(library).filter { $0.kind == SyncItemKind.group.rawValue }.map { try groupObject($0.revision) }
        XCTAssertEqual(groups.map(\.name), ["SYNTHETIC-EMPTY"], "the empty group the list gains is created here")
    }

    func testTheLegacyAgentFileWriteCapturesItsRotation() async throws {
        let (library, macs) = try await makeMember()
        let created = try library.vault.createFileCredential(.init(
            name: "SYNTHETIC-KEY", snapshot: try FileImport.FrozenFile(originalFilename: "synthetic.pem",
                                                                      bytes: Data("synthetic-old".utf8))), using: .allow)
        try confirm(library, try build(library, macs))
        let bytes = Data("synthetic-new".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        func frozen(_ ticket: BrokerApprovalTicket? = nil) -> BrokerFrozenFile {
            BrokerFrozenFile(operationID: "synthetic-rotation", credentialID: created.id, targetID: created.id,
                             operation: .modify, previousDigest: created.contentDigest, originalFilename: "synthetic.pem",
                             bytes: bytes, byteCount: bytes.count, digest: digest,
                             approvalRequestID: ticket?.requestID, approvalCapability: ticket?.capability)
        }
        let ticket = try library.vault.approvalRequests.submit(.init(
            operationID: "synthetic-rotation", credentialID: created.id, targetID: created.id, operation: .modify,
            payloadDigest: frozen().approvalPayloadDigest), trustedCredentialDeadline: .none)
        _ = try library.vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability,
                                                      decision: .once)
        try library.vault.commitAgentFileWrite(frozen(ticket))
        let rotation = try intent(library, credential: created.id)
        XCTAssertEqual(rotation.action, .update)
        XCTAssertEqual(try object(rotation.revision).components.first?.value,
                       .file(filename: "synthetic.pem", bytes: bytes))
    }
}
