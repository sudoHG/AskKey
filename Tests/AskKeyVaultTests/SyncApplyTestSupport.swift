import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// Software Macs that write one library's statements and versions for the apply tests: real
/// hybrid signatures, synthetic content only. The chain view comes from the statements they
/// sign, as the receiver would hand it to the Vault.
final class SyncApplyMacs {
    let libraryID: SyncID
    private var identities: [String: SoftwareDeviceIdentity] = [:]
    private(set) var admissions: [String: SyncDigest] = [:]
    private(set) var statements: [SyncStatement] = []

    init(libraryID: SyncID) throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        self.libraryID = libraryID
    }

    func identity(_ name: String) throws -> SoftwareDeviceIdentity {
        if let identity = identities[name] { return identity }
        let identity = SoftwareDeviceIdentity()
        try identity.freeze(platform: .macOS)
        identities[name] = identity
        return identity
    }

    var state: SyncChainState {
        get throws {
            try statements.dropFirst().reduce(SyncChainState(found: statements[0])) { try $0.appending($1) }
        }
    }

    /// `here` names the software Mac this library is, when it is a member.
    func context(frozen: Bool = false, excluded: Set<SyncDigest> = [], here: String? = nil) throws -> SyncApplyContext {
        SyncApplyContext(permit: try permit, eligibility: SyncEligibility(state: try state, departureExclusions: excluded),
                         frozen: frozen, ownDevice: try here.map { try identity($0).deviceID })
    }

    /// Stands until `access` closes.
    let access = DeviceUpgradeAccess(enabled: true)
    var permit: SyncPermit {
        get throws { SyncPermit(try access.permit(), libraryID: libraryID, userRecordName: "synthetic-account") }
    }

    /// Founds the library as `founder`, who then adds each of `others`.
    func found(_ founder: String, adding others: [String] = []) async throws {
        try await sign(.found(member(founder)), by: founder, envelopes: [.zero], admitting: founder)
        for other in others { try await add(other, by: founder) }
    }

    /// `signer` adds `name`, which gets an admission of its own if it was a member before.
    func add(_ name: String, by signer: String) async throws {
        try await sign(.add(member(name), enrollmentTag: Self.digest("tag \(name) \(statements.count)"), enrollerHeadCounter: 1),
                       by: signer, envelopes: [.zero], admitting: name)
    }

    /// `signer` removes `name`, listing `versions` as its departed entries.
    func remove(_ name: String, by signer: String, listing versions: [SyncItemVersion] = []) async throws {
        let target = try XCTUnwrap(admissions[name])
        let state = try state
        let departed = versions.map { SyncStatement.DepartedVersion(writerAdmission: target, itemID: $0.itemID,
                                                                     versionDigest: $0.digest) }
        try await sign(.remove(target: target, exposure: .lostOrOutOfControl, newEpoch: state.newestEpoch + 1,
                               departed: departed, recoveryKey: .keep),
                       by: signer, envelopes: state.members.map(\.digest).filter { $0 != target })
    }

    /// `name` leaves without a final head; no Rotate follows yet.
    func leave(_ name: String) async throws {
        try await sign(.leave(.leaveSync, finalHead: nil), by: name, envelopes: [])
    }

    /// `name` leaves with a final head that lists `versions`.
    func leave(_ name: String, listing versions: [SyncItemVersion]) async throws -> SyncHead {
        let state = try state, admission = try XCTUnwrap(admissions[name]), last = try XCTUnwrap(statements.last)
        let head = try SyncHead.make(
            libraryID: libraryID, headID: XCTUnwrap(state.admission(admission)).member.headID, memberAdmission: admission, counter: 1,
            epoch: state.newestEpoch, chainPosition: last.position, chainDigest: last.digest,
            writtenAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: versions.map { .init(itemID: $0.itemID, vector: $0.vector, digest: $0.digest) }, branches: [],
            identity: identity(name))
        try await sign(.leave(.leaveSync, finalHead: .init(counter: head.counter, digest: head.digest)), by: name, envelopes: [])
        return head
    }

    /// `signer` rotates, which settles every pending Leave.
    func rotate(by signer: String) async throws {
        let state = try state
        try await sign(.rotate(leaves: state.pendingLeaves, newEpoch: state.newestEpoch + 1, departed: [], recoveryKey: .keep),
                       by: signer, envelopes: state.members.map(\.digest))
    }

    /// A version `writer` signs under its admission, with the counters each named Mac holds, and those of `others`,
    /// device IDs of no Mac here. Nil content is a tombstone.
    func item(_ writer: String, _ itemID: SyncID, _ counters: [String: UInt64], kind: SyncItemKind = .credential,
              origin: SyncID? = nil, resolves: [SyncDigest] = [], content: Data?, contentFormat: UInt16? = nil,
              firstEpoch: UInt32 = 1, wrapEpoch: UInt32 = 1, admission: SyncDigest? = nil,
              library: SyncID? = nil, others: [DeviceID: UInt64] = [:]) throws -> SyncInboundItem {
        var vector = others
        for (name, counter) in counters { vector[try identity(name).deviceID] = counter }
        let version = try SyncItemVersion.make(
            kind: kind, libraryID: library ?? libraryID, itemID: itemID, originID: origin,
            writerAdmission: try admission ?? XCTUnwrap(admissions[writer]), firstEpoch: firstEpoch,
            writtenAt: Date(timeIntervalSince1970: 1_800_000_000), vector: SyncVersionVector(vector),
            resolves: resolves.sorted(), contentFormat: contentFormat ?? (content == nil ? 0 : 1),
            content: content ?? Data(), identity: identity(writer))
        return SyncInboundItem(version: version, wrapEpoch: wrapEpoch)
    }

    /// ADR 0012's credential object for a text credential, as a writer encodes it.
    static func credential(_ name: String, value: String = "synthetic-value", permission: CredentialPermission = .ask,
                           group: String? = nil, mapping: String? = nil, expiresAt: Date? = nil,
                           deletedAt: Date? = nil) throws -> Data {
        let component = CredentialComponentInput(name: mapping ?? "VALUE", value: .text(value),
                                                 delivery: mapping.map { .environmentVariable($0) } ?? .none)
        let credential = BackupSnapshot.Credential(
            name: name, payloadKind: .text, components: [component], usageInstructions: "", privateNotes: "",
            groupName: group, permission: permission, expiresAt: expiresAt,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000), updatedAt: Date(timeIntervalSince1970: 1_800_000_100),
            deletedAt: deletedAt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(CodedCredential(credential))
    }

    static func digest(_ text: String) -> SyncDigest { SyncDigest(rawValue: Data(SHA256.hash(data: Data(text.utf8))))! }
    static func id(_ text: String) -> SyncID { SyncID(rawValue: Data(SHA256.hash(data: Data(text.utf8)).prefix(16)))! }

    private func member(_ name: String) throws -> SyncStatement.Member {
        // A Mac that is added again gets another head.
        let head = admissions[name] == nil ? "head \(name)" : "head \(name) \(statements.count)"
        return .init(card: try XCTUnwrap(identity(name).frozenCard), headID: Self.id(head), displayName: name)
    }

    private func sign(_ body: SyncStatement.Body, by name: String, envelopes: [SyncDigest],
                      admitting admitted: String? = nil) async throws {
        let predecessor = statements.last
        let statement = try await SyncStatement.make(
            libraryID: libraryID, position: predecessor.map { $0.position + 1 } ?? 0,
            predecessor: predecessor?.digest ?? .zero,
            signer: predecessor == nil ? .zero : try XCTUnwrap(admissions[name]),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(statements.count)), body: body,
            envelopes: envelopes.enumerated().map {
                .init(recipient: $0.element, digest: Self.digest("envelope \(statements.count) \($0.offset)"))
            },
            recoveryEnvelope: nil, identity: identity(name), approvalReason: "sign")
        statements.append(statement)
        if let admitted { admissions[admitted] = statement.digest }
    }
}

/// A library on this Mac with the Macs that write to it, for the apply tests.
class SyncApplyTestCase: SyncPermissionTestCase {
    /// A library whose chain `founder` founds and to which it adds `others`, with Use Allow
    /// from other Macs written for it.
    func makeSyncLibrary(_ founder: String = "A", adding others: [String] = ["B", "C"], allowRemote: Bool = true,
                         now: @escaping () -> Date = Date.init) async throws -> (SyncPermissionLibrary, SyncApplyMacs) {
        let library = try makeLibrary(now: now)
        let macs = try SyncApplyMacs(libraryID: library.libraryID)
        try await macs.found(founder, adding: others)
        try library.vault.saveSyncAllowRemote(allowRemote, libraryID: library.libraryID)
        return (library, macs)
    }

    @discardableResult
    func apply(_ library: SyncPermissionLibrary, _ macs: SyncApplyMacs, _ items: SyncInboundItem...,
               frozen: Bool = false) throws -> [SyncApplyOutcome] {
        let excluded = try library.vault.syncHeldDigests()
        return try library.vault.applySyncItems(items, context: macs.context(frozen: frozen, excluded: excluded))
    }

    func record(_ library: SyncPermissionLibrary, _ itemID: SyncID) throws -> SyncItemRecord? {
        try library.store.readSyncTables { try $0.itemRecord(itemID) }
    }

    /// The credential bound to the item.
    func credentialID(_ library: SyncPermissionLibrary, _ itemID: SyncID) throws -> String {
        try XCTUnwrap(try record(library, itemID)?.credentialID)
    }

    func stored(_ library: SyncPermissionLibrary, _ id: String) throws -> CredentialRecord {
        let store = try library.store
        return try store.db.read { db in
            try store.authenticatedCredential(try XCTUnwrap(try CredentialRecord.fetchOne(db, key: id)))
        }
    }

    func value(_ library: SyncPermissionLibrary, _ id: String) throws -> String? {
        try library.vault.revealTextCredential(id: id, using: .allow).value
    }

    /// What an agent can do with the credential named `name`, through the Broker's own read
    /// authorization.
    func agent(_ library: SyncPermissionLibrary, named name: String) throws -> AgentView {
        do {
            switch try library.vault.authorizeAgentCredential(named: name, operation: .read, caller: .init(name: "Codex")) {
            case .allowed: return .allowed
            case .requiresApproval: return .approval
            }
        } catch VaultError.credentialUnavailable {
            return .unavailable
        }
    }

    func events(_ library: SyncPermissionLibrary) throws -> [SyncEvent] { try library.vault.syncEvents() }

    /// Moves the manual clock, then opens the management session again, which a long move ends.
    func advance(_ clock: ManualDeviceClock, _ library: SyncPermissionLibrary, by interval: TimeInterval) throws {
        clock.advance(by: interval)
        try library.vault.beginManagementSession(using: .allow)
    }

    /// Flips a byte of the sealed payload, as damage on disk would, so the row no longer opens.
    func breakRow(_ library: SyncPermissionLibrary, _ table: String, _ column: String, _ key: DatabaseValueConvertible) throws {
        let store = try library.store
        try store.db.write { db in
            var sealed = try XCTUnwrap(try Data.fetchOne(db, sql: "SELECT sealed FROM \(table) WHERE \(column) = ?", arguments: [key]))
            sealed[sealed.count - 1] ^= 1
            try db.execute(sql: "UPDATE \(table) SET sealed = ? WHERE \(column) = ?", arguments: [sealed, key])
            XCTAssertEqual(db.changesCount, 1)
        }
    }

    /// Every row that a change of membership may write, as stored, so that a row that is written again is another one.
    func storedRows(_ library: SyncPermissionLibrary) throws -> [String: [Row]] {
        let store = try library.store
        return try store.db.read { db in
            var rows: [String: [Row]] = [:]
            for table in ["credentials", "config", "sync_records", "sync_held", "sync_outbound", "sync_events", "sync_recycle",
                          "sync_set_aside", "sync_exposures", "sync_state"] {
                rows[table] = try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY rowid")
            }
            return rows
        }
    }

    /// The credential's local recycle clock.
    func clockRow(_ library: SyncPermissionLibrary, _ id: String) throws -> String? {
        try library.store.readSyncTables { try $0.recycleClock(credentialID: id) }
    }
}
