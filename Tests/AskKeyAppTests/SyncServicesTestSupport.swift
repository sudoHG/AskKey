import AskKeyDevicesTestSupport
import AskKeyTestSupport
import GRDB
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Every transport that a Mac's services made, and every call of each, in order.
final class SyncTransportLog: @unchecked Sendable {
    enum Event: Equatable {
        case made, fetch, send, read, scan, createZone, deleteZone, listZones, cancel
        /// A fetch or a send has returned.
        case returned
        /// Somebody waits for a call that did not respond.
        case awaitsReturn
    }

    private let lock = NSLock()
    private var noted: [Event] = []
    private var handed: [SyncRecordName] = []

    /// The name of every record that was to be saved, in order.
    var saves: [SyncRecordName] { lock.withLock { handed } }
    var events: [Event] { lock.withLock { noted } }
    func count(_ event: Event) -> Int { events.count { $0 == event } }
    /// The transport made last has been asked for a fetch.
    var hasFetched: Bool { events.reversed().prefix { $0 != .made }.contains(.fetch) }

    /// What becomes of one batch instead of being sent.
    struct Fault {
        /// `isSaved`: CloudKit has it all the same, and only the answer is lost.
        let error: SyncTransportError, isSaved: Bool
    }
    private var faulting: (@Sendable (SyncOutboundBatch) async -> Fault?)?
    /// Runs with each batch, before CloudKit has it.
    func onSend(_ body: (@Sendable (SyncOutboundBatch) async -> Fault?)?) { lock.withLock { faulting = body } }
    fileprivate func fault(for batch: SyncOutboundBatch) async -> Fault? { await lock.withLock { faulting }?(batch) }
    private var failing: SyncTransportError?
    /// What every fetch and every scan fails with while this is set.
    var fetchError: SyncTransportError? {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    fileprivate func note(_ event: Event) { lock.withLock { noted.append(event) } }
    fileprivate func note(_ batch: SyncOutboundBatch) { lock.withLock { handed += batch.saves.map(\.name) } }
}

private struct SyncCountedTransport: SyncTransport {
    let base: any SyncTransport
    let log: SyncTransportLog

    func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                  sink: any SyncInboundSink) async throws(SyncTransportError) -> [SyncUnreadRecord] {
        log.note(.scan)
        if let error = log.fetchError { throw error }
        return try await base.scanZone(zone: zone, permit: permit, limit: limit, sink: sink)
    }
    func fetch(zone: SyncID, permit: SyncPermit, limit: Duration, sink: any SyncInboundSink) async throws(SyncTransportError) -> SyncFetchExtent {
        log.note(.fetch)
        defer { log.note(.returned) }
        if let error = log.fetchError { throw error }
        return try await base.fetch(zone: zone, permit: permit, limit: limit, sink: sink)
    }
    func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        log.note(.send)
        log.note(batch)
        defer { log.note(.returned) }
        guard let fault = await log.fault(for: batch) else { return await base.send(batch, permit: permit) }
        if fault.isSaved { _ = await base.send(batch, permit: permit) }
        return Dictionary(uniqueKeysWithValues: batch.saves.map { ($0.name, .failed(fault.error)) })
    }
    func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                      permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        log.note(.read)
        return try await base.fetchRecords(named: names, zone: zone, permit: permit)
    }
    func missingRecords(named names: [SyncRecordName], zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) -> Set<SyncRecordName> {
        log.note(.read)
        return try await base.missingRecords(named: names, zone: zone, permit: permit)
    }
    func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        log.note(.createZone)
        try await base.createZone(zone, permit: permit)
    }
    func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        log.note(.deleteZone)
        try await base.deleteZone(zone, permit: permit)
    }
    func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] {
        log.note(.listZones)
        return try await base.libraryZones(permit: permit)
    }
    func cancelAll() {
        log.note(.cancel)
        base.cancelAll()
    }
    func stuckCallReturned() async {
        log.note(.awaitsReturn)
        await base.stuckCallReturned()
    }
}

/// The App's device services on one Mac, over what the Mac's own coordinator left in its library. That one has stopped by
/// then: what the person does here goes through `mac`, and what syncs is the services'.
@MainActor
final class SyncServicesMac {
    let mac: SyncTestMac
    let script = DeviceTestScript()
    let log = SyncTransportLog()
    private(set) var devices: DeviceCoordinator!
    private var holds: [InMemorySyncTransport.Hold] = []
    private var preparing: ((InMemorySyncTransport) -> Void)?

    var sync: SyncServices { devices.sync! }
    var state: SyncServicesState { sync.state }
    /// Nil unless the services sync and have read it.
    var status: SyncStatus? { if case .running(let status) = state { status } else { nil } }
    var isRunning: Bool { if case .running = state { true } else { false } }
    /// It has fetched, nothing runs, and everything here is in CloudKit, also by the status.
    var isIdle: Bool {
        get async {
            guard log.hasFetched, await sync.running?.schedule?.isResting == true else { return false }
            return status?.waitingCount == 0 && (try? mac.isIdle) == true
        }
    }

    /// What the approval keys of the services' identities have been asked to sign, over every launch.
    var approvals: Int { mac.backend.restoredIdentities.reduce(0) { $0 + $1.approvalReasons.count } }

    init(_ mac: SyncTestMac) {
        self.mac = mac
        let make = mac.backend.syncTransport!
        mac.backend.syncTransport = { [weak self, log] in
            log.note(.made)
            let transport = SyncCountedTransport(base: make($0), log: log)
            MainActor.assumeIsolated { self?.prepareTransport() }
            return transport
        }
        mac.backend.accountState = .available(userRecordName: SyncTestMac.account)
    }

    /// A new process of the App: the gate is closed until its account check has ended.
    func launch(automaticPolling: Bool = false) async {
        await mac.coordinator?.stop()
        mac.vault.deviceAccess.invalidateAccount()
        let devices = DeviceCoordinatorHarness.makeCoordinator(vault: mac.vault, backend: mac.backend, script: script, automaticPolling: automaticPolling)
        self.devices = devices
        mac.vault.setDeviceServicesStopHandler { MainActor.assumeIsolated { devices.stopForLocalErase() } }
        devices.start()
        await devices.launchTask?.value
    }

    /// The process ends, and with it what it still ran, also a call that a failed test left held.
    func quit() async {
        devices?.stop()
        for hold in holds { Task { await hold.release() } }
        holds = []
        await devices?.sync?.ended()
    }

    func hold(_ call: InMemorySyncTransport.Call, at point: InMemorySyncTransport.Hold.Point = .reply,
              ignoringCancel: Bool = false) -> InMemorySyncTransport.Hold {
        let hold = mac.transport.holdNext(call, at: point, ignoringCancel: ignoringCancel)
        holds.append(hold)
        return hold
    }

    /// Runs `body` with the transport that the services make next, before its first call.
    func prepare(_ body: @escaping (InMemorySyncTransport) -> Void) { preparing = body }

    private func prepareTransport() {
        let body = preparing
        preparing = nil
        body?(mac.transport)
    }

    /// It tries no Leave unless `leavesBeforeErase` was called after the launch.
    func erase(word: String = "ERASE") async throws {
        try await mac.vault.eraseLocalLibrary(confirmation: word, language: .english, using: .accepted)
    }

    /// As the App does it at its launch.
    func leavesBeforeErase() { mac.vault.setLocalEraseFarewell { [weak devices] in await devices?.leaveBeforeErase($0) } }
}

extension SyncSchedule {
    var isResting: Bool { !isFetching && cycle == nil }
}

extension SyncTestMac {
    /// Stores this Mac's identity, as pairing or joining does before there is a binding.
    func storeIdentity() throws {
        _ = try vault.saveDeviceIdentityKeyBlobs(identity.base.storedBlobs(platform: .macOS))
    }

    /// Changes the library behind the App's back.
    func execute(_ sql: String) throws { try vault.store.db.write { try $0.execute(sql: sql) } }

    /// The recycled credential `name` has been in the Recycle Bin for much longer than thirty days.
    func expire(_ name: String) throws {
        let id = try XCTUnwrap(try vault.listRecycledTextCredentials().first { $0.name == name }).id
        try vault.store.writeSyncTables { try $0.startRecycleClock(credentialID: id, at: Date(timeIntervalSince1970: 1_000_000_000)) }
    }

    /// What sync keeps in the Keychain. The rest is phone pairing's, which notes the account that is signed in.
    var syncKeychainItems: [DeviceKeychainAccount: Data] {
        library.keys.deviceItems.filter { [.syncWriterMark, .syncAllowRemote].contains($0.key) }
    }

    /// Every row of the library but those of `excluded`, each with its bytes.
    func rows(without excluded: Set<String> = []) throws -> [String] {
        try vault.store.db.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").filter { !excluded.contains($0) }
                .flatMap { table in
                    try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"").map { row in
                        table + row.databaseValues.map { value in
                            if case .blob(let data) = value.storage { " " + data.base64EncodedString() } else { " \(value)" }
                        }.joined()
                    }.sorted()
                }
        }
    }
}

/// Runs the App's device services on some of its Macs, and ends them before it closes the Macs.
@MainActor
class SyncServicesTestCase: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    private var opened: [SyncServicesMac] = []

    override func tearDown() async throws {
        try await closeServices()
        try await super.tearDown()
    }

    func closeServices() async throws {
        for services in opened { await services.quit() }
        opened = []
    }

    func services(on mac: Mac) -> SyncServicesMac {
        let services = SyncServicesMac(mac)
        opened.append(services)
        return services
    }

    /// A Mac with an identity, in no library.
    func alone() throws -> SyncServicesMac {
        let mac = try mac("B")
        try mac.storeIdentity()
        return services(on: mac)
    }

    /// Waits until B has nothing left to do, over the transport that was made as number `made`, and `condition` holds.
    func rest(_ b: SyncServicesMac, _ what: String, made: Int = 1, line: UInt = #line, where condition: () throws -> Bool = { true }) async throws {
        try await until(what, line: line) {
            guard try b.log.count(.made) == made && condition() else { return false }
            return await b.isIdle
        }
    }

    /// Lets everything that was started on the main actor and in the actors run as far as it can.
    func settle(_ services: SyncServicesMac) async {
        for _ in 0..<200 { await Task.yield() }
        await services.sync.ended()
        for _ in 0..<200 { await Task.yield() }
    }
}
