import AskKeyBroker
import Foundation
import XCTest
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a Mac shows of a credential, in the list or in the Recycle Bin.
struct SyncShownCredential: Equatable {
    /// Nil in the Recycle Bin, which reveals nothing.
    var value: String?
    var permission: CredentialPermission = .ask
    var group: String?
    var expiresAt: Date?

    static func used(_ value: String, _ permission: CredentialPermission = .ask, group: String? = nil,
                     expiresAt: Date? = nil) -> Self {
        .init(value: value, permission: permission, group: group, expiresAt: expiresAt)
    }

    static func recycled(_ permission: CredentialPermission = .ask, group: String? = nil, expiresAt: Date? = nil) -> Self {
        .init(value: nil, permission: permission, group: group, expiresAt: expiresAt)
    }
}

/// A Mac ("Here") that joins a library which A founded and B writes to. Synthetic values only.
class SyncMergeTestCase: SyncConflictTestCase {
    /// This Mac with its Add on the chain, waiting to merge.
    func makeJoining(adding others: [String] = ["B", "Here"],
                     now: @escaping () -> Date = Date.init) async throws -> (SyncPermissionLibrary, Macs) {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }), now: now)
        let macs = try Macs(libraryID: library.libraryID)
        try await macs.found("A", adding: others)
        try join(library, macs)
        return (library, macs)
    }

    /// Begins a binding to the library of `macs`, as after this Mac's Add. An earlier one has to have ended.
    func join(_ library: SyncPermissionLibrary, _ macs: Macs) throws {
        let binding = try library.vault.beginSyncBinding(libraryID: macs.libraryID, userRecordName: "synthetic-account",
                                                         enrollment: enrollment(macs))
        try library.vault.updateSyncChain(.init(admission: try XCTUnwrap(macs.admissions["Here"]),
                                                following: try XCTUnwrap(macs.statements.last).digest), binding: try XCTUnwrap(binding.id))
    }

    /// This Mac's, which waits to merge.
    func enrollment(_ macs: Macs) throws -> SyncEnrollment {
        let state = try macs.state, own = try XCTUnwrap(state.admission(XCTUnwrap(macs.admissions["Here"])))
        let member = try XCTUnwrap(own.addedBy.flatMap(state.admission)), transcript = Macs.digest("transcript")
        let result = SyncEnrollmentResult(
            libraryID: macs.libraryID, memberCard: member.card, memberDisplayName: member.member.displayName, joinerCard: own.card,
            joinerDisplayName: own.member.displayName, transcript: transcript,
            enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: transcript), deadline: .distantFuture,
            confirmation: .init(joinerID: own.card.deviceID, transcript: transcript, signature: Data()), sealedConfirmation: nil)
        return SyncEnrollment(result, state: .pendingMerge)
    }

    /// The person cancels the join.
    func cancel(_ library: SyncPermissionLibrary) throws {
        let join = try XCTUnwrap(library.vault.unfinishedSyncJoin())
        try library.vault.updateSyncEnrollment(join.enrollment.transcript, from: join.enrollment.state,
                                               to: .cancelled(consentEnds: .distantFuture))
    }

    /// Ends this Mac's membership, whose `versions` A accepts, and adds it to the same library again.
    func rejoin(_ library: SyncPermissionLibrary, _ macs: Macs, listing versions: [SyncItemVersion] = []) async throws {
        try library.store.writeSyncTables { try $0.endBinding(.removed) }
        try await macs.remove("Here", by: "A", listing: versions)
        try await macs.add("Here", by: "A")
        try join(library, macs)
    }

    /// Stages `items`, one of each record, as a complete scan does, and judges them.
    func scan(_ library: SyncPermissionLibrary, _ macs: Macs, _ items: [SyncInboundItem], ownName: String = "Here",
              newerRecords: Int = 0, finalHeads: [SyncHead] = []) throws -> SyncMergeInventory {
        let vault = library.vault, binding = try XCTUnwrap(vault.syncBinding()?.id)
        try vault.clearSyncStage(binding: binding)
        try vault.stageSyncPage(.init(records: Self.records(items)), binding: binding)
        let open: @Sendable (SyncStagedRecord) throws -> SyncInboundItem = { try Self.item($0.record, of: items) }
        let eligibility = SyncEligibility(state: try macs.state, finalHeads: finalHeads)
        let records = try vault.syncStagedRows(binding: binding).map { row in
            try Self.judged(row, open(vault.syncStagedRecord(row, binding: binding)), by: eligibility)
        }
        return SyncMergeInventory(binding: binding, libraryID: macs.libraryID, tip: try XCTUnwrap(macs.statements.last).digest,
                                  ownDevice: try here(macs), ownName: ownName, eligibility: eligibility, records: records,
                                  newerRecords: newerRecords, open: open)
    }

    /// One record of each of `items`. A stand-in for the sealed body says which of them it is.
    static func records(_ items: [SyncInboundItem]) -> [SyncFetchedRecord] {
        items.enumerated().map { index, item in
            SyncFetchedRecord(type: .item, name: SyncRecordName.item(item.version.itemID).text, formatVersion: 1,
                              epoch: Int64(item.wrapEpoch), body: Data([UInt8(index >> 8), UInt8(index & 0xff)]),
                              systemFields: Data("fields".utf8))
        }
    }

    static func item(_ record: SyncFetchedRecord?, of items: [SyncInboundItem]) throws -> SyncInboundItem {
        let index = [UInt8](try XCTUnwrap(record?.body)), item = items[Int(index[0]) << 8 | Int(index[1])]
        return SyncInboundItem(version: item.version, wrapEpoch: item.wrapEpoch, systemFields: record?.systemFields)
    }

    static func judged(_ row: SyncStagedRow, _ item: SyncInboundItem, by eligibility: SyncEligibility) -> SyncMergeRecord {
        let version = item.version
        return SyncMergeRecord(row: row, itemID: version.itemID, kind: version.kind, digest: version.digest,
                               verdict: eligibility.verdict(for: version, wrapEpoch: item.wrapEpoch))
    }

    func plan(_ library: SyncPermissionLibrary, _ macs: Macs, _ items: [SyncInboundItem],
              ownName: String = "Here") throws -> SyncMergePlan {
        try library.vault.planSyncMerge(scan(library, macs, items, ownName: ownName))
    }

    func commit(_ library: SyncPermissionLibrary, _ macs: Macs, _ plan: SyncMergePlan, _ inventory: SyncMergeInventory,
                allowRemote: Bool = true) throws {
        let session = try library.vault.authorizeSyncMerge(using: .allow)
        try library.vault.commitSyncMerge(plan, with: inventory, allowRemote: allowRemote, session: session, under: macs.permit)
    }

    /// The plan the person saw, and its commit over a new scan.
    @discardableResult
    func merge(_ library: SyncPermissionLibrary, _ macs: Macs, _ items: [SyncInboundItem], ownName: String = "Here",
               allowRemote: Bool = true) throws -> SyncMergePlan {
        let plan = try plan(library, macs, items, ownName: ownName)
        try commit(library, macs, plan, scan(library, macs, items, ownName: ownName), allowRemote: allowRemote)
        return plan
    }

    /// A credential of the library, written by B unless `writer` is another one.
    func remote(_ macs: Macs, _ name: String, _ value: String, _ permission: CredentialPermission = .ask, item: String? = nil,
                group: String? = nil, expiresAt: Date? = nil, deletedAt: Date? = nil, writer: String = "B",
                counters: [String: UInt64]? = nil, epoch: UInt32 = 1) throws -> SyncInboundItem {
        try macs.item(writer, Macs.id(item ?? name), counters ?? [writer: 1], content: Macs.credential(
            name, value: value, permission: permission, group: group, expiresAt: expiresAt, deletedAt: deletedAt),
            firstEpoch: epoch, wrapEpoch: epoch)
    }

    /// A change of A's to the library's credential `origin`, which stands beside it as a branch; a deletion without content.
    func branch(_ macs: Macs, _ name: String, of origin: SyncID, _ counters: [String: UInt64], _ content: Data?) throws -> SyncInboundItem {
        try macs.item("A", Macs.id(name), counters, kind: .branch, origin: origin, content: content)
    }

    /// What closed a branch of `origin`.
    func cleanup(_ macs: Macs, _ name: String, of origin: SyncID, _ counters: [String: UInt64]) throws -> SyncInboundItem {
        try macs.item("A", Macs.id(name), counters, kind: .branch, origin: origin,
                      resolves: [Macs.digest("one side"), Macs.digest("other side")], content: nil)
    }

    /// A text credential of this Mac's.
    @discardableResult
    func local(_ library: SyncPermissionLibrary, _ name: String, _ value: String, _ permission: CredentialPermission = .ask,
               group: String? = nil, expiresAt: Date? = nil, recycled: Bool = false) throws -> String {
        let id = try library.vault.createTextCredential(.init(name: name, value: value, groupName: group, permission: permission,
                                                              expiresAt: expiresAt), using: .allow).id
        if recycled { try library.vault.deleteTextCredential(id: id, using: .allow) }
        return id
    }

    /// Everything a Mac shows, by name. Two of one name fail the test.
    func shown(_ library: SyncPermissionLibrary) throws -> [String: SyncShownCredential] {
        let vault = library.vault
        let used = try vault.listTextCredentials().map {
            ($0.name, SyncShownCredential(value: try vault.revealTextCredential(id: $0.id, using: .allow).value,
                                          permission: $0.permission, group: $0.groupName, expiresAt: $0.expiresAt))
        }
        let recycled = try vault.listRecycledTextCredentials().map {
            ($0.name, SyncShownCredential(value: nil, permission: $0.permission, group: $0.groupName, expiresAt: $0.expiresAt))
        }
        return Dictionary(used + recycled) { first, _ in
            XCTFail("two credentials of one name")
            return first
        }
    }

    /// Another Mac that has the library's `items`, for what it shows once it has applied what this Mac sent.
    func otherMac(_ library: SyncPermissionLibrary, _ macs: Macs, _ items: [SyncInboundItem]) throws -> SyncPermissionLibrary {
        let other = try secondMac(library)
        _ = try other.vault.applySyncItems(items, context: macs.context())
        return other
    }

    /// Sends everything queued here, and applies it on `other`.
    @discardableResult
    func deliver(_ library: SyncPermissionLibrary, _ macs: Macs, to other: SyncPermissionLibrary,
                 epoch: UInt32 = 1) throws -> [SyncItemVersion] {
        let built = try build(library, macs, epoch: epoch)
        for version in built {
            XCTAssertTrue(try library.vault.confirmSyncVersion(itemID: version.itemID, digest: version.digest, wrapEpoch: epoch,
                                                               systemFields: nil, permit: macs.permit))
        }
        _ = try other.vault.applySyncItems(built.map { SyncInboundItem(version: $0, wrapEpoch: epoch) },
                                           context: macs.context(excluded: try other.vault.syncHeldDigests()))
        return built
    }
}
