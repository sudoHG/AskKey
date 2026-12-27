import AskKeyBroker
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import CryptoKit
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// One Mac of a synced library: a real temporary library, software keys that count their approval
/// signatures, and an in-memory transport on a server the test shares between Macs. Synthetic values only.
@MainActor
final class SyncTestMac {
    nonisolated static let account = "synthetic-account"
    nonisolated static let libraryID = SyncID(rawValue: Data(repeating: 7, count: 16))!

    /// Counts what the approval key signs. Its message key signs nothing while it is refused, as after an identity error, and
    /// the next envelope does not open once that is asked for.
    final class Identity: DeviceIdentity, @unchecked Sendable {
        struct Refused: Error {}

        let base = SoftwareDeviceIdentity()
        private let lock = NSLock()
        private var signed = 0
        private var refuses = false
        private var failsOpening = false
        private var beforeSigning: (@Sendable () -> Void)?
        var approvals: Int { lock.withLock { signed } }
        var refusesMessageKey: Bool {
            get { lock.withLock { refuses } }
            set { lock.withLock { refuses = newValue } }
        }

        /// False again once an envelope did not open for it.
        var failsNextOpening: Bool {
            get { lock.withLock { failsOpening } }
            set { lock.withLock { failsOpening = newValue } }
        }

        /// Runs before each signature of the message key.
        func onMessageSignature(_ body: (@Sendable () -> Void)?) { lock.withLock { beforeSigning = body } }

        var messagePublicKey: P256.Signing.PublicKey { base.messagePublicKey }
        var agreementPublicKey: P256.KeyAgreement.PublicKey { base.agreementPublicKey }
        var approvalPublicKey: P256.Signing.PublicKey { base.approvalPublicKey }
        var latticeKeys: DeviceLatticeKeys? { base.latticeKeys }
        var frozenCard: DeviceCard? { base.frozenCard }
        func decapsulate(_ encapsulation: Data) throws -> SymmetricKey { try base.decapsulate(encapsulation) }
        func signWithMessageKey(_ data: Data) throws -> Data {
            lock.withLock { beforeSigning }?()
            if refusesMessageKey { throw Refused() }
            return try base.signWithMessageKey(data)
        }
        func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data, preSharedKey: HPKEPreSharedKey?) throws -> Data {
            if failsNextOpening {
                failsNextOpening = false
                throw Refused()
            }
            return try base.openHPKE(ciphertext, encapsulatedKey: encapsulatedKey, info: info, preSharedKey: preSharedKey)
        }
        func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
            lock.withLock { signed += 1 }
            return try await base.signWithApprovalKey(data, reason: reason)
        }
    }

    let name: String
    let library: AgentAccessPolicyTestLibrary
    let identity = Identity()
    let clock = ManualDeviceClock(Date(timeIntervalSince1970: 1_800_000_000))
    /// The time that the transport's deadlines run on.
    let awake = ManualAwakeClock()
    /// How far the Vault's own time is ahead of the real one. It ends the management session, and `clock` does not.
    let vaultLead = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    let backend: FakeDeviceServicesBackend
    let server: InMemorySyncServer
    private(set) var transport: InMemorySyncTransport!
    private(set) var coordinator: SyncCoordinator!
    private var headCounter: UInt64 = 0
    /// The most sealed bytes one pass of the next coordinator holds.
    var budget = SyncStagedRow.budget
    /// Its fetches leave out what this Mac saved, as CKSyncEngine's do, also after a relaunch.
    var leavesOutOwnSaves = false { didSet { transport?.leavesOutOwnSaves = leavesOutOwnSaves } }

    var vault: Vault { library.vault }
    var card: DeviceCard { identity.frozenCard! }
    /// Counts the times that this Mac is added. Each admission has a head and an enrollment of its own.
    var stay = 1
    private var stayName: String { stay == 1 ? name : "\(name) \(stay)" }
    var member: SyncStatement.Member { .init(card: card, headID: Self.digest("head \(stayName)").id, displayName: name) }
    var transcript: SyncDigest { Self.transcript(stayName) }
    var admission: SyncDigest { get throws { try XCTUnwrap(vault.syncBinding()?.admission.flatMap(SyncDigest.init(rawValue:))) } }
    var pass: SyncChainPass { get async throws { let pass = await coordinator.pass; return try XCTUnwrap(pass) } }
    /// The bytes of a statement stored and not yet settled.
    var stored: Data? { get throws { try vault.store.readSyncTables { try $0.pendingAppend()?.statement } } }

    /// `inbox` carries what device services send each other, so Macs that pair have to share it.
    init(_ name: String, on server: InMemorySyncServer, inbox: InMemoryDeviceTransport = InMemoryDeviceTransport()) throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        (self.name, self.server) = (name, server)
        library = try AgentAccessPolicyTestLibrary(approvalRequests: BrokerApprovalStateMachine(authenticate: { _ in true })) { [vaultLead] in
            Date(timeIntervalSinceNow: vaultLead.withLock { $0 })
        }
        try identity.base.freeze(platform: .macOS)
        backend = FakeDeviceServicesBackend(transport: inbox, clock: clock)
        try vault.beginManagementSession(using: .accepted)
        openGate()
        backend.syncTransport = { [weak self, awake] state in
            let transport = InMemorySyncTransport(server: server, device: name, state: state?.data, clock: awake)
            MainActor.assumeIsolated {
                if let state {
                    // This read fails while a test opens the library again, which says nothing.
                    do {
                        let binding = try self?.vault.syncBinding()
                        XCTAssertEqual(state.library.rawValue, binding?.libraryID)
                    } catch {}
                }
                transport.leavesOutOwnSaves = self?.leavesOutOwnSaves ?? false
                self?.transport = transport
            }
            return transport
        }
    }

    nonisolated static func digest(_ text: String) -> SyncDigest { SyncDigest(rawValue: Data(SHA256.hash(data: Data(text.utf8))))! }

    func openGate(account: String = SyncTestMac.account) {
        vault.deviceAccess.finishRecheck(vault.deviceAccess.beginRecheck(), account: account) { true }
    }

    func reopenGate() {
        vault.deviceAccess.invalidateAccount()
        openGate()
    }

    /// Starts a binding and its coordinator.
    func begin(over wrap: (@Sendable (any SyncTransport) -> any SyncTransport)? = nil) throws {
        _ = try vault.beginSyncBinding(libraryID: Self.libraryID, userRecordName: Self.account)
        try launch(over: wrap)
    }

    /// A new coordinator and transport over what is stored, as after a crash.
    func relaunch(over wrap: (@Sendable (any SyncTransport) -> any SyncTransport)? = nil) async throws {
        await coordinator?.stop()
        try launch(over: wrap)
    }

    private func launch(over wrap: (@Sendable (any SyncTransport) -> any SyncTransport)?) throws {
        if let wrap, let make = backend.syncTransport { backend.syncTransport = { wrap(make($0)) } }
        coordinator = try XCTUnwrap(SyncCoordinator(vault: vault, backend: backend, identity: identity, budget: budget))
    }

    func close() async throws {
        await coordinator?.stop()
        try library.close()
    }

    var authorization: SyncSignatureAuthorization {
        SyncSignatureAuthorization(vault: vault) { _, _ in .authenticated(.allow) }
    }

    func grant(_ operations: SyncApprovedOperation...) async throws -> SyncSignatureGrant {
        try await authorization.grant(Set(operations), in: Self.libraryID, reason: "synthetic")
    }

    /// What T12's commit does for the binding.
    func becomeMember() throws {
        try vault.initializeSyncPermissions(libraryID: Self.libraryID, allowRemote: true, bindings: [])
    }

    func found() async throws {
        try begin()
        let grant = try await grant(.found(member))
        try await coordinator.found(member, approvedBy: grant)
        try becomeMember()
    }

    nonisolated static func transcript(_ name: String) -> SyncDigest { digest("transcript \(name)") }

    /// A consent to add `other`.
    func consent(toAdd other: SyncTestMac) async throws -> SyncSignatureGrant {
        try await grant(.add(other.member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: other.transcript)))
    }

    /// Its envelope holds every epoch, or `epochs` when the others are retired.
    @discardableResult
    func add(_ other: SyncTestMac, holding epochs: Set<UInt32>? = nil, approvedBy grant: SyncSignatureGrant? = nil) async throws -> SyncStatement {
        let (member, transcript) = (other.member, other.transcript)
        let tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
        let consent = if let grant { grant } else { try await consent(toAdd: other) }
        return try await coordinator.append(approvedBy: consent) { pass in
            SyncChainDraft(body: .add(member, enrollmentTag: tag, enrollerHeadCounter: 1),
                           epochKeys: pass.keyring.epochKeys.filter { epochs?.contains($0.key) ?? true }, transcript: transcript)
        }
    }

    /// Joins after `member` added this Mac.
    func join(addedBy member: SyncTestMac) async throws {
        try begin()
        let joined = try await coordinator.join(transcript: transcript, addedBy: member.card)
        XCTAssertEqual(joined, .joined)
        try becomeMember()
        try await coordinator.refresh()
    }

    @discardableResult
    func remove(_ target: SyncDigest) async throws -> SyncStatement {
        try await coordinator.append { pass in
            guard pass.chain.state.isMember(target) else { return nil }
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .remove(target: target, exposure: .replacedOrReset, newEpoch: epoch, departed: [], recoveryKey: .keep),
                                  epochKeys: pass.keyring.epochKeys.merging([epoch: SymmetricKey(size: .bits256)]) { $1 })
        }
    }

    @discardableResult
    func rotate() async throws -> SyncStatement {
        try await coordinator.append { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .rotate(leaves: pass.chain.state.pendingLeaves, newEpoch: epoch, departed: [], recoveryKey: .keep),
                                  epochKeys: pass.keyring.epochKeys.merging([epoch: SymmetricKey(size: .bits256)]) { $1 })
        }
    }

    /// Leaves, and names `finalHead`.
    @discardableResult
    func leave(naming finalHead: SyncHead? = nil) async throws -> SyncStatement {
        let named = finalHead.map { SyncStatement.FinalHead(counter: $0.counter, digest: $0.digest) }
        return try await coordinator.append(approvedBy: try await grant(.leave(.leaveSync))) { _ in
            SyncChainDraft(body: .leave(.leaveSync, finalHead: named))
        }
    }

    /// A head this Mac writes about its chain, or about any position and digest, and as its own or, as a
    /// forgery, as another member's. Without a `counter` it is the next one.
    func signedHead(_ counter: UInt64? = nil, listing versions: [SyncHead.Version] = [], branches: [SyncHead.Branch] = [],
                    at position: UInt32? = nil, digest: SyncDigest? = nil, epoch: UInt32? = nil,
                    as claimed: SyncTestMac? = nil) async throws -> SyncHead {
        let pass = try await pass, author = claimed ?? self
        if claimed == nil { headCounter = counter ?? headCounter + 1 }
        return try SyncHead.make(libraryID: Self.libraryID, headID: author.member.headID, memberAdmission: author.admission,
                                 counter: claimed == nil ? headCounter : counter ?? 100,
                                 epoch: epoch ?? pass.chain.state.newestEpoch, chainPosition: position ?? pass.chain.state.position,
                                 chainDigest: digest ?? pass.chain.tip.digest, writtenAt: clock.now(), versions: versions,
                                 branches: branches, identity: identity)
    }

    /// The head as the record that holds it. For an epoch this Mac lacks it is sealed under the first one's key.
    func sealed(_ head: SyncHead) async throws -> SyncFetchedRecord {
        let keys = try await pass.keyring.epochKeys, key = try XCTUnwrap(keys[head.epoch] ?? keys[1])
        let sealed = try head.sealed(contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Self.libraryID, epoch: head.epoch))
        return SyncFetchedRecord(type: .head, name: SyncRecordName.head(head.headID).text, formatVersion: 1, epoch: Int64(head.epoch),
                                 body: sealed, systemFields: Data())
    }

    func head(_ counter: UInt64? = nil, listing versions: [SyncHead.Version] = [], branches: [SyncHead.Branch] = [],
              at position: UInt32? = nil, digest: SyncDigest? = nil, epoch: UInt32? = nil,
              as claimed: SyncTestMac? = nil) async throws -> SyncFetchedRecord {
        try await sealed(signedHead(counter, listing: versions, branches: branches, at: position, digest: digest, epoch: epoch, as: claimed))
    }
}

extension ManagementAuthenticator {
    /// Confirms only what the App's prompt for system authentication would ask: a reason that its helper process takes.
    static let accepted = ManagementAuthenticator { ManagementAuthenticationSubprocess.accepts(reasonKey: $0, argumentCount: 0) }
}

/// The reasons that an operation gave, confirmed as `ManagementAuthenticator.accepted` does, or other lines of a test.
final class SyncReasons: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var values: [String] { lock.withLock { stored } }
    func append(_ value: String) { lock.withLock { stored.append(value) } }
    var authenticator: ManagementAuthenticator {
        ManagementAuthenticator { reason in
            self.append(reason)
            return ManagementAuthenticator.accepted.confirm(reason: reason)
        }
    }
}

extension SyncItemVersion {
    /// This version in a head's list.
    var listing: SyncHead.Version { .init(itemID: itemID, vector: vector, digest: digest) }
}

private extension SyncDigest {
    var id: SyncID { SyncID(rawValue: rawValue.prefix(16))! }
}

/// Runs `body` with Macs on one server, and closes them all.
@MainActor
class SyncCoordinatorTestCase: XCTestCase {
    private(set) var server = InMemorySyncServer()
    private(set) var inbox = InMemoryDeviceTransport()
    private(set) var macs: [SyncTestMac] = []

    override func setUp() async throws {
        // A call that never returns must fail the run, not hang it.
        let watchdog = Task.detached {
            try await Task.sleep(for: .seconds(90))
            fatalError("a call is still running")
        }
        addTeardownBlock { watchdog.cancel() }
    }

    override func tearDown() async throws { try await startOver() }

    /// Closes every Mac and empties the account.
    func startOver() async throws {
        for mac in macs { try await mac.close() }
        (macs, server, inbox) = ([], InMemorySyncServer(), InMemoryDeviceTransport())
    }

    func mac(_ name: String, on other: InMemorySyncServer? = nil) throws -> SyncTestMac {
        let mac = try SyncTestMac(name, on: other ?? server, inbox: inbox)
        macs.append(mac)
        return mac
    }

    /// A founds, and adds each of the others, who then join.
    func library(_ names: String...) async throws -> [SyncTestMac] {
        let macs = try names.map { try mac($0) }
        try await macs[0].found()
        for other in macs.dropFirst() {
            try await macs[0].add(other)
            try await other.join(addedBy: macs[0])
        }
        for mac in macs { try await mac.coordinator.refresh() }
        return macs
    }

    func assertThrows<T>(_ expected: some Error, file: StaticString = #filePath, line: UInt = #line,
                         _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(String(reflecting: error), String(reflecting: expected), file: file, line: line)
        }
    }

    /// Both statements reach the server though each names the same predecessor, `second` first. Each Mac follows its own.
    func fork(_ mac: SyncTestMac, _ first: @escaping @MainActor () async throws -> SyncStatement,
              _ second: () async throws -> SyncStatement) async throws -> (SyncStatement, SyncStatement) {
        server.ignoresChangeTags = true
        defer { server.ignoresChangeTags = false }
        let hold = mac.transport.holdNext(.send, at: .request)
        let task = Task { try await first() }
        await hold.reached()
        let other = try await second()
        await hold.release()
        return (try await task.value, other)
    }

    func record(_ name: SyncRecordName) throws -> SyncFetchedRecord {
        try XCTUnwrap(server.records(in: SyncTestMac.libraryID).first { $0.name == name.text })
    }

    func insert(_ record: SyncFetchedRecord) { server.insert(record, in: SyncTestMac.libraryID) }

    /// A statement as only a newer version reads it: the record in a newer format, or, `sealed`, in this version's format with
    /// a newer statement in it.
    func newer(_ record: SyncFetchedRecord, sealed: Bool, membershipKey: SymmetricKey) throws -> SyncFetchedRecord {
        var record = record
        if sealed {
            let key = SyncKeys.membershipRecordKey(membershipKey: membershipKey, libraryID: SyncTestMac.libraryID)
            let name = try XCTUnwrap(SyncRecordName(text: record.name))
            record.body = try SyncSealing.seal(Data([2]), key: key, libraryID: SyncTestMac.libraryID, name: name, epoch: 0)
        } else { record.formatVersion += 1 }
        return record
    }

    /// Stages records as a fetch would, several copies of one included.
    func stage(_ records: [SyncFetchedRecord], deletions: [String] = [], on mac: SyncTestMac) throws {
        let binding = try XCTUnwrap(mac.vault.syncBinding()?.id)
        for (index, record) in records.enumerated() {
            var record = record
            record.systemFields = Data("staged \(index)".utf8)
            try mac.vault.stageSyncPage(SyncInboundPage(records: [record]), binding: binding)
        }
        if !deletions.isEmpty { try mac.vault.stageSyncPage(SyncInboundPage(records: [], deletions: deletions), binding: binding) }
    }
}

/// Calls `starting` with the deadline of each fetch or scan, `handing` with its sink, and `then` once it has returned.
struct SyncObservedReads: SyncTransport {
    let base: any SyncTransport
    var starting: @Sendable (Duration) -> Void = { _ in }
    var handing: @Sendable (any SyncInboundSink) -> Void = { _ in }
    var then: @Sendable () -> Void = {}

    func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                  sink: any SyncInboundSink) async throws(SyncTransportError) -> [SyncUnreadRecord] {
        starting(limit)
        handing(sink)
        let unread = try await base.scanZone(zone: zone, permit: permit, limit: limit, sink: sink)
        then()
        return unread
    }
    func fetch(zone: SyncID, permit: SyncPermit, limit: Duration, sink: any SyncInboundSink) async throws(SyncTransportError) -> SyncFetchExtent {
        starting(limit)
        handing(sink)
        let extent = try await base.fetch(zone: zone, permit: permit, limit: limit, sink: sink)
        then()
        return extent
    }
    func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        await base.send(batch, permit: permit)
    }
    func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                      permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        try await base.fetchRecords(named: names, zone: zone, permit: permit)
    }
    func missingRecords(named names: [SyncRecordName], zone: SyncID,
                        permit: SyncPermit) async throws(SyncTransportError) -> Set<SyncRecordName> {
        try await base.missingRecords(named: names, zone: zone, permit: permit)
    }
    func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) { try await base.createZone(zone, permit: permit) }
    func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) { try await base.deleteZone(zone, permit: permit) }
    func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] { try await base.libraryZones(permit: permit) }
    func cancelAll() { base.cancelAll() }
    func stuckCallReturned() async { await base.stuckCallReturned() }
}
