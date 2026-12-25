import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// This Mac's counters for the build tests: each call returns the next one.
final class SyncTestCounters {
    private var last: UInt64

    init(after last: UInt64 = 0) {
        self.last = last
    }

    func next() -> UInt64 {
        last += 1
        return last
    }
}

/// A member library for the outbound tests: the chain founded by A, which adds B and this Mac ("Here") by default,
/// with this Mac's binding stored, so its local changes record intents. Synthetic values only.
class SyncOutboundTestCase: SyncApplyTestCase {
    typealias Macs = SyncApplyMacs
    let counters = SyncTestCounters()

    func makeMember(adding others: [String] = ["B", "Here"], allowRemote: Bool = true,
                    now: @escaping () -> Date = Date.init) async throws -> (SyncPermissionLibrary, SyncApplyMacs) {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }), now: now)
        let macs = try SyncApplyMacs(libraryID: library.libraryID)
        try await macs.found("A", adding: others)
        try library.vault.saveSyncAllowRemote(allowRemote, libraryID: library.libraryID)
        try library.store.writeSyncTables {
            try $0.setState(.binding, SyncBindingPayload(libraryID: library.libraryID).encoded())
        }
        return (library, macs)
    }

    /// Applies arrivals as this Mac's receiver would, knowing its own device.
    @discardableResult
    func receive(_ library: SyncPermissionLibrary, _ macs: SyncApplyMacs, _ items: SyncInboundItem...,
                 frozen: Bool = false) throws -> [SyncApplyOutcome] {
        let excluded = try library.vault.syncHeldDigests()
        return try library.vault.applySyncItems(items, context: macs.context(frozen: frozen, excluded: excluded, here: "Here"))
    }

    /// Builds what is due as this Mac, under epoch 1 unless `epoch` is given, with this test's counters unless `counter` is.
    @discardableResult
    func build(_ library: SyncPermissionLibrary, _ macs: SyncApplyMacs, frozen: Bool = false, libraryID: SyncID? = nil,
               epoch: UInt32 = 1, counter: (() -> UInt64)? = nil) throws -> [SyncItemVersion] {
        let context = SyncBuildContext(permit: try macs.permit, libraryID: libraryID ?? library.libraryID,
                                       writerAdmission: try XCTUnwrap(macs.admissions["Here"]), epoch: epoch,
                                       identity: try macs.identity("Here"), frozen: frozen,
                                       nextCounter: counter ?? { [counters] in counters.next() })
        return try library.vault.buildSyncVersions(context).map { try $0.version() }
    }

    /// A group version `writer` signs.
    func group(_ macs: SyncApplyMacs, _ writer: String, _ itemID: SyncID, _ counters: [String: UInt64],
               _ name: String, present: Bool = true) throws -> SyncInboundItem {
        try macs.item(writer, itemID, counters, kind: .group,
                      content: Data(#"{"name":"\#(name)","present":\#(present)}"#.utf8))
    }

    /// This Mac's device ID, the writer of what it builds.
    func here(_ macs: SyncApplyMacs) throws -> DeviceID { try macs.identity("Here").deviceID }

    /// Confirms each version as the send would once CloudKit saved it.
    func confirm(_ library: SyncPermissionLibrary, _ versions: [SyncItemVersion]) throws {
        let permit = SyncPermit(try DeviceUpgradeAccess(enabled: true).permit(), libraryID: library.libraryID,
                                userRecordName: "synthetic-account")
        for version in versions {
            XCTAssertTrue(try library.vault.confirmSyncVersion(itemID: version.itemID, digest: version.digest,
                                                               wrapEpoch: 1, systemFields: nil, permit: permit))
        }
    }

    /// The version as another Mac receives it.
    func arrival(_ version: SyncItemVersion) -> SyncInboundItem {
        SyncInboundItem(version: version, wrapEpoch: 1)
    }

    func intents(_ library: SyncPermissionLibrary) throws -> [SyncIntent] {
        try library.vault.syncPendingIntents()
    }

    /// The single pending intent for the credential.
    func intent(_ library: SyncPermissionLibrary, credential id: String,
                file: StaticString = #filePath, line: UInt = #line) throws -> SyncIntent {
        let matching = try intents(library).filter { $0.credentialID == id }
        XCTAssertEqual(matching.count, 1, "one pending intent", file: file, line: line)
        return try XCTUnwrap(matching.first, file: file, line: line)
    }

    /// The credential object an intent's revision or a version carries.
    func object(_ content: Data?) throws -> BackupSnapshot.Credential {
        try SyncObjectCoding.storedCredential(try XCTUnwrap(content))
    }

    func groupObject(_ content: Data?) throws -> (name: String, present: Bool) {
        try SyncObjectCoding.group(try XCTUnwrap(content))
    }

    func itemID(of intent: SyncIntent) throws -> SyncID { try intent.item }

    /// A text credential from another Mac, applied here.
    func remoteCredential(_ library: SyncPermissionLibrary, _ macs: SyncApplyMacs, _ name: String,
                          permission: CredentialPermission = .ask, expiresAt: Date? = nil,
                          counter: UInt64 = 1) throws -> (item: SyncInboundItem, id: String) {
        let item = try macs.item("B", Macs.id(name), ["B": counter], content: Macs.credential(
            name, permission: permission, expiresAt: expiresAt))
        XCTAssertEqual(try receive(library, macs, item), [.applied])
        return (item, try credentialID(library, Macs.id(name)))
    }

    /// The agent text write, approved and committed.
    @discardableResult
    func agentCommit(_ vault: Vault, _ action: AgentTextWriteAction) throws -> AgentTextWriteResult {
        let request = AgentTextWriteRequest(operationID: UUID().uuidString, action: action, callerName: "Synthetic Agent",
                                            callerPurpose: "Synthetic outbound fixture")
        guard case let .submitted(ticket) = try vault.requestAgentTextWrite(request) else {
            throw VaultError.credentialUnavailable
        }
        _ = try vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .once)
        return try vault.commitAgentTextWrite(request, requestID: ticket.requestID, capability: ticket.capability)
    }
}
