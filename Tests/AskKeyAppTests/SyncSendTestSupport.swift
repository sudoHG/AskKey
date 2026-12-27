import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What one Mac hands to its transport, and what a test does at that moment.
final class SyncSendLog: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [SyncOutboundBatch] = []
    private var read: [SyncRecordName] = [], looked: [SyncRecordName] = []
    private var fetched = 0
    private var before: (@Sendable (SyncOutboundBatch) -> Void)?

    /// Every batch, in order.
    var batches: [SyncOutboundBatch] { lock.withLock { sent } }
    /// Every record read by name.
    var reads: [SyncRecordName] { lock.withLock { read } }
    /// Every name asked for that may be missing.
    var looks: [SyncRecordName] { lock.withLock { looked } }
    /// How many fetches have started.
    var fetchCount: Int { lock.withLock { fetched } }
    /// The names of the saves that are no head, by batch, without the batches of heads and statements alone.
    var items: [[SyncRecordName]] {
        batches.map { $0.saves.map(\.name).filter { $0.recordType == .item } }.filter { !$0.isEmpty }
    }
    var headCount: Int { batches.count { $0.saves.contains { $0.name.recordType == .head } } }

    /// Runs before the transport takes a batch.
    func onSend(_ body: (@Sendable (SyncOutboundBatch) -> Void)?) { lock.withLock { before = body } }
    func clear() { lock.withLock { (sent, read, looked, fetched) = ([], [], [], 0) } }

    fileprivate func note(_ batch: SyncOutboundBatch) {
        lock.withLock {
            sent.append(batch)
            return before
        }?(batch)
    }
    fileprivate func note(_ names: [SyncRecordName]) { lock.withLock { read += names } }
    fileprivate func look(_ names: [SyncRecordName]) { lock.withLock { looked += names } }
    fileprivate func noteFetch() { lock.withLock { fetched += 1 } }
}

private struct SyncLoggedTransport: SyncTransport {
    let base: any SyncTransport
    let log: SyncSendLog

    func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                  sink: any SyncInboundSink) async throws(SyncTransportError) -> [SyncUnreadRecord] {
        try await base.scanZone(zone: zone, permit: permit, limit: limit, sink: sink)
    }
    func fetch(zone: SyncID, permit: SyncPermit, limit: Duration, sink: any SyncInboundSink) async throws(SyncTransportError) -> SyncFetchExtent {
        log.noteFetch()
        return try await base.fetch(zone: zone, permit: permit, limit: limit, sink: sink)
    }
    func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        log.note(batch)
        return await base.send(batch, permit: permit)
    }
    func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                      permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        log.note(names)
        return try await base.fetchRecords(named: names, zone: zone, permit: permit)
    }
    func missingRecords(named names: [SyncRecordName], zone: SyncID,
                        permit: SyncPermit) async throws(SyncTransportError) -> Set<SyncRecordName> {
        log.look(names)
        return try await base.missingRecords(named: names, zone: zone, permit: permit)
    }
    func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) { try await base.createZone(zone, permit: permit) }
    func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) { try await base.deleteZone(zone, permit: permit) }
    func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] { try await base.libraryZones(permit: permit) }
    func cancelAll() { base.cancelAll() }
    func stuckCallReturned() async { await base.stuckCallReturned() }
}

extension SyncTestMac {
    /// Logs what this Mac sends from here on, and leaves it with an applied fetch, and its head sent unless `isFresh`.
    func logged(isFresh: Bool = false) async throws -> SyncSendLog {
        let log = SyncSendLog()
        try await relaunch { SyncLoggedTransport(base: $0, log: log) }
        try await coordinator.refresh()
        if !isFresh { try await send() }
        log.clear()
        return log
    }

    /// Batches until nothing more may go now, as the schedule's cycle runs them. Returns how many turns it took.
    @discardableResult
    func send(file: StaticString = #filePath, line: UInt = #line) async throws -> Int {
        for turn in 1...400 {
            guard try await coordinator.sendBatch() else { return turn }
        }
        XCTFail("the cycle does not end", file: file, line: line)
        return 400
    }

    /// One cycle: a scheduled fetch, and what it leaves to send.
    func sync(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await coordinator.refresh()
        try await send(file: file, line: line)
    }

    // MARK: What the person does here

    @discardableResult
    func create(_ name: String, _ value: String = "synthetic-value", permission: CredentialPermission = .ask,
                group: String? = nil) throws -> SyncID {
        let id = try vault.createTextCredential(.init(name: name, value: value, groupName: group, permission: permission), using: .accepted).id
        return try XCTUnwrap(itemID(id))
    }

    private func itemID(_ credentialID: String) throws -> SyncID? {
        try vault.store.readSyncTables { try $0.itemRecord(credentialID: credentialID)?.itemID }
    }

    /// The credential named `name`, in the list or the Recycle Bin.
    private func credential(_ name: String) throws -> ManagedTextCredential {
        try XCTUnwrap(try (vault.listTextCredentials() + vault.listRecycledTextCredentials()).first { $0.name == name }, name)
    }

    func item(_ name: String) throws -> SyncID { try XCTUnwrap(itemID(credential(name).id), name) }

    func change(_ name: String, to value: String) throws {
        let credential = try credential(name)
        _ = try vault.updateTextCredential(id: credential.id, expectedTag: credential.rowTag,
                                           .init(name: name, value: value, groupName: credential.groupName, permission: credential.permission),
                                           using: .accepted)
    }

    func set(_ name: String, _ permission: CredentialPermission) throws {
        let credential = try credential(name)
        try vault.updateCredentialPermission(id: credential.id, expectedTag: credential.rowTag, permission: permission, using: .accepted)
    }

    func recycle(_ name: String) throws {
        let credential = try credential(name)
        try vault.deleteTextCredential(id: credential.id, expectedTag: credential.rowTag, using: .accepted)
    }

    func restore(_ name: String) throws {
        let credential = try credential(name)
        try vault.restoreRecycledTextCredential(id: credential.id, expectedTag: credential.rowTag, using: .accepted)
    }

    /// Deletes for good, from the Recycle Bin.
    func delete(_ name: String) throws {
        let credential = try credential(name)
        if credential.deletedAt == nil { try recycle(name) }
        try vault.permanentlyDeleteRecycledTextCredential(id: credential.id, expectedTag: self.credential(name).rowTag, using: .accepted)
    }

    /// Decides the only open conflict, or the one of the credential `name`.
    func decide(_ choice: SyncResolutionChoice, on name: String? = nil) throws {
        let itemID = try name.map(item), conflicts = try vault.syncConflicts().filter { itemID == nil || $0.itemID == itemID }
        XCTAssertEqual(conflicts.count, 1)
        try vault.resolveSyncConflict(try XCTUnwrap(conflicts.first), choice: choice, renameSuffix: { "(copy \($0))" }, using: .accepted)
    }

    // MARK: What it says

    /// Its list, its groups and what is open. A credential that one Mac deleted for good stays in the other's Recycle Bin,
    /// so that one is left out.
    var shown: [String] {
        get throws {
            try credentials.filter { !$0.hasSuffix("(deleted)") } + vault.listCredentialGroups().map { "group " + $0 }
                + vault.syncConflicts().map { "conflict \($0.itemID)" }.sorted()
        }
    }
    var status: SyncStatus { get async throws { try await coordinator.status } }
    var isIdle: Bool { get throws { try vault.syncOutboundStatus(writer: identity.deviceID).waiting.isEmpty } }
}

extension SyncCoordinatorTestCase {
    func name(_ mac: SyncTestMac, _ credential: String) throws -> SyncRecordName { .item(try mac.item(credential)) }

    /// A value whose record is an asset.
    func large(_ letter: String = "x") -> String { String(repeating: letter, count: 1_000_000) }

    /// Lets the others run until `condition` holds, and ends the test when it still does not after twenty seconds.
    func until(_ what: String, line: UInt = #line, _ condition: () async throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while try await !condition() {
            guard ContinuousClock.now < end else {
                XCTFail("still waiting until \(what)", line: line)
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    /// The version that the server has of an item, as `mac` opens it.
    func onServer(_ itemID: SyncID, for mac: SyncTestMac) async throws -> SyncItemVersion? {
        guard let record = server.records(in: SyncTestMac.libraryID).first(where: { $0.name == SyncRecordName.item(itemID).text }) else {
            return nil
        }
        let epoch = UInt32(record.epoch), keys = try await mac.pass.keyring.epochKeys, key = try XCTUnwrap(keys[epoch])
        let opened = try SyncItemVersion.open(
            record: try XCTUnwrap(record.body), name: .item(itemID), libraryID: SyncTestMac.libraryID, formatVersion: record.formatVersion,
            epoch: record.epoch, contentKey: SyncKeys.contentKey(epochKey: key, libraryID: SyncTestMac.libraryID, epoch: epoch))
        guard case .current(let version) = opened else { return nil }
        return version
    }

    /// Lets every Mac sync until nothing is left to send, and checks that all show the open conflict of `itemID`. Until it is
    /// decided, each shows its own side.
    func assertConflict(on itemID: SyncID, _ macs: [SyncTestMac], _ message: String = "", file: StaticString = #filePath,
                        line: UInt = #line) async throws {
        for _ in 0..<3 { for mac in macs { try await mac.sync(file: file, line: line) } }
        for mac in macs {
            XCTAssertEqual(try mac.vault.syncConflicts().map(\.itemID), [itemID], "\(mac.name) \(message)", file: file, line: line)
            XCTAssertTrue(try mac.isIdle, "\(mac.name) has nothing left to send \(message)", file: file, line: line)
        }
    }

    /// Lets every Mac sync until nothing is left to send, and checks that all show the same library, and `expected` if given.
    func assertSame(_ macs: [SyncTestMac], _ expected: [String]? = nil, _ message: String = "", file: StaticString = #filePath,
                    line: UInt = #line) async throws {
        for _ in 0..<3 { for mac in macs { try await mac.sync(file: file, line: line) } }
        let libraries = try macs.map { try $0.shown }
        for (index, mac) in macs.enumerated() {
            XCTAssertEqual(libraries[index], expected ?? libraries[0], "\(mac.name) \(message)", file: file, line: line)
            XCTAssertTrue(try mac.isIdle, "\(mac.name) has nothing left to send \(message)", file: file, line: line)
        }
    }
}
