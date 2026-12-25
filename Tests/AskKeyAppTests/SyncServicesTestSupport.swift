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
    }

    private let lock = NSLock()
    private var noted: [Event] = []

    var events: [Event] { lock.withLock { noted } }
    func count(_ event: Event) -> Int { events.count { $0 == event } }
    /// The transport made last has been asked for a fetch.
    var hasFetched: Bool { events.reversed().prefix { $0 != .made }.contains(.fetch) }
    fileprivate func note(_ event: Event) { lock.withLock { noted.append(event) } }
}

private struct SyncCountedTransport: SyncTransport {
    let base: any SyncTransport
    let log: SyncTransportLog

    func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration, sink: any SyncInboundSink) async throws(SyncTransportError) {
        log.note(.scan)
        try await base.scanZone(zone: zone, permit: permit, limit: limit, sink: sink)
    }
    func fetch(zone: SyncID, permit: SyncPermit, limit: Duration, sink: any SyncInboundSink) async throws(SyncTransportError) {
        log.note(.fetch)
        defer { log.note(.returned) }
        try await base.fetch(zone: zone, permit: permit, limit: limit, sink: sink)
    }
    func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        log.note(.send)
        defer { log.note(.returned) }
        return await base.send(batch, permit: permit)
    }
    func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                      permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        log.note(.read)
        return try await base.fetchRecords(named: names, zone: zone, permit: permit)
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

    var sync: SyncServices { devices.sync! }
    var state: SyncServicesState { sync.state }
    /// Nil unless the services sync and have read it.
    var status: SyncStatus? { if case .running(let status) = state { status } else { nil } }
    var isRunning: Bool { if case .running = state { true } else { false } }
    /// It has fetched, nothing runs, and everything here is in CloudKit, also by the status.
    var isIdle: Bool {
        get async {
            guard log.hasFetched, await sync.running?.schedule.isResting == true else { return false }
            return status?.waitingCount == 0 && (try? mac.isIdle) == true
        }
    }

    init(_ mac: SyncTestMac) {
        self.mac = mac
        let make = mac.backend.syncTransport!
        mac.backend.syncTransport = { [log] in
            log.note(.made)
            return SyncCountedTransport(base: make($0), log: log)
        }
        mac.backend.accountState = .available(userRecordName: SyncTestMac.account)
    }

    /// A new process of the App: the gate is closed until its account check has ended.
    func launch() async {
        await mac.coordinator?.stop()
        mac.vault.deviceAccess.invalidateAccount()
        let devices = DeviceCoordinatorHarness.makeCoordinator(vault: mac.vault, backend: mac.backend, script: script, automaticPolling: false)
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

    func hold(_ call: InMemorySyncTransport.Call, ignoringCancel: Bool = false) -> InMemorySyncTransport.Hold {
        let hold = mac.transport.holdNext(call, ignoringCancel: ignoringCancel)
        holds.append(hold)
        return hold
    }

    func erase() throws { try mac.vault.eraseLocalLibrary(confirmation: "ERASE", language: .english, using: .allow) }
}

private extension SyncSchedule {
    var isResting: Bool { !isFetching && cycle == nil }
}

extension SyncTestMac {
    /// Stores this Mac's identity, as pairing or joining does before there is a binding.
    func storeIdentity() throws {
        _ = try vault.saveDeviceIdentityKeyBlobs(identity.base.storedBlobs(platform: .macOS))
    }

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
