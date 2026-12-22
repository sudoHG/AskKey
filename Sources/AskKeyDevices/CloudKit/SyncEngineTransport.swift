import CloudKit
import Foundation
import os

/// An engine with its delegate, which the engine itself holds only weakly.
final class SyncEngineHandle: Sendable {
    let engine: any SyncCloudKitEngine
    let delegate: SyncEngineDelegate

    init(engine: any SyncCloudKitEngine, delegate: SyncEngineDelegate) {
        self.engine = engine
        self.delegate = delegate
    }

    /// One engine call. It returns only when a cancel it was sent has returned too, so that nothing
    /// holds the engine afterwards.
    fileprivate func call(_ body: (any SyncCloudKitEngine) async throws -> Void) async -> Result<Void, any Error> {
        let cancel = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let result: Result<Void, any Error>
        do {
            result = .success(try await withTaskCancellationHandler { try await body(engine) } onCancel: { [engine] in
                cancel.withLock { $0 = Task { await engine.cancelOperations() } }
            })
        } catch { result = .failure(error) }
        await cancel.withLock { $0 }?.value
        return result
    }
}

/// `SyncTransport` on CKSyncEngine with automatic sync off, and on plain operations where the seam
/// asks for them (credential-sync spec → Transport seam → The engine).
public final class CKSyncEngineSyncTransport: SyncTransport, @unchecked Sendable {
    /// Apple allows one engine on a database, so every transport of the process uses this slot.
    static let processSlot = SyncEngineSlot<SyncEngineHandle>()

    private let cloudKit: any SyncCloudKit
    private let uploads: URL
    private let slot: SyncEngineSlot<SyncEngineHandle>
    private let deadline: SyncTransportDeadline
    private let position: SyncEnginePosition
    private let lock = NSLock()
    private var hasFetched = false
    private var cancels: [UUID: @Sendable () -> Void] = [:]
    /// The engine whose subscription was looked for, or is being looked for now.
    private weak var subscribedEngine: SyncEngineDelegate?

    /// `state` is what `sink` last committed. `sink` is held weakly, and takes the states that come
    /// outside a fetch until the first fetch names its own. `uploads` is a directory for the files
    /// that assets are uploaded from; the App deletes what is left in it at launch.
    public convenience init(containerIdentifier: String, state: Data?, sink: any SyncInboundSink & AnyObject, uploads: URL) {
        self.init(cloudKit: SyncCloudKitContainer(containerIdentifier: containerIdentifier), state: state, sink: sink, uploads: uploads)
    }

    init(cloudKit: any SyncCloudKit, state: Data?, sink: any SyncInboundSink & AnyObject, uploads: URL,
         slot: SyncEngineSlot<SyncEngineHandle> = processSlot, deadline: SyncTransportDeadline = SyncTransportDeadline()) {
        self.cloudKit = cloudKit
        self.uploads = uploads
        self.slot = slot
        self.deadline = deadline
        position = SyncEnginePosition(state: state, sink: sink)
    }

    // MARK: Engine calls

    public func fetch(zone: SyncID, permit: SyncPermit, limit: Duration,
                      sink: any SyncInboundSink) async throws(SyncTransportError) {
        let account = try permit.accountPermit(for: zone)
        lock.withLock { hasFetched = true }
        try await call(account) {
            let (end, engine) = try await self.onEngine(permit, limit: limit) { handle in
                let report = SyncFetchReport(sink: sink)
                try handle.delegate.begin(report)
                let options = CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([CKRecordZone.ID(library: zone)]),
                                                               operationGroup: .sync(limit: limit))
                let end = try handle.delegate.end(report, await handle.call { try await $0.fetchChanges(options) })
                return end == .tokenExpired ? nil : end
            }
            guard end == .complete else {
                // To the engine a zone it has never seen is one without changes.
                engine.retire()
                throw try await self.zones(account).contains(zone) ? SyncTransportError.other : .zoneMissing
            }
            self.checkSubscription(of: engine, account)
        }
    }

    public func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        guard !batch.saves.isEmpty || !batch.deletions.isEmpty else { return [:] }
        let zoneID = CKRecordZone.ID(library: permit.libraryID)
        let files = SyncUploadFiles(in: uploads)
        defer { files.remove() }
        let saves: [CKRecord]
        do {
            saves = try batch.saves.map { record in
                let asset = SyncSealing.usesAsset(sealedCount: record.body.count) ? try files.write(record.body) : nil
                return SyncRecordMapping.record(for: record, in: zoneID, asset: asset)
            }
        } catch { return batch.outcomes(reported: [:], otherwise: .other) }
        let request = CKSyncEngine.RecordZoneChangeBatch(
            recordsToSave: saves,
            recordIDsToDelete: batch.deletions.map { CKRecord.ID(recordName: $0.text, zoneID: zoneID) },
            atomicByZone: batch.atomic
        )
        let report = SyncSendReport(request, permit: permit.accountPermit)
        let isPlain = batch.atomic && !lock.withLock { hasFetched }
        do {
            try await call(permit.accountPermit) {
                try await isPlain ? self.sendPlain(request, report, permit) : self.sendOnEngine(report, permit)
            }
            return batch.outcomes(reported: report.outcomes, otherwise: .other)
        } catch {
            return batch.outcomes(reported: report.outcomes, otherwise: error)
        }
    }

    private func sendOnEngine(_ report: SyncSendReport, _ permit: SyncPermit) async throws {
        let limit = SyncTransportDeadline.standard
        _ = try await onEngine(permit, limit: limit) { handle in
            try handle.delegate.begin(report)
            let options = CKSyncEngine.SendChangesOptions(scope: .zoneIDs([CKRecordZone.ID(library: permit.libraryID)]),
                                                          operationGroup: .sync(limit: limit))
            // Only this makes the engine ask for a batch: its own list of changes stays empty.
            handle.engine.setHasPendingUntrackedChanges(true)
            let result = await handle.call { try await $0.sendChanges(options) }
            handle.engine.setHasPendingUntrackedChanges(false)
            try handle.delegate.endSend()
            try await self.readConflicts(of: report, permit, under: handle.delegate.delivery)
            return try result.get()
        }
    }

    /// Before the first fetch there may be no member yet, and so no engine.
    private func sendPlain(_ request: CKSyncEngine.RecordZoneChangeBatch, _ report: SyncSendReport, _ permit: SyncPermit) async throws {
        try await plain(permit.accountPermit) { attempt in
            let operation = CKModifyRecordsOperation(recordsToSave: request.recordsToSave, recordIDsToDelete: request.recordIDsToDelete)
            operation.savePolicy = .ifServerRecordUnchanged
            operation.isAtomic = request.atomicByZone
            let saves: [CKRecord.ID: Result<CKRecord, any Error>] = try await self.cloudKit.results(
                of: operation, under: attempt, limit: SyncTransportDeadline.standard
            ) { item, done in
                operation.perRecordSaveBlock = item
                operation.modifyRecordsResultBlock = done
            }
            try attempt.checked { report.record(saves: saves.map { ($0.key, $0.value) }, deletions: []) }
            try await self.readConflicts(of: report, permit, under: attempt)
        }
    }

    /// Part of the send, within its deadline.
    private func readConflicts(of report: SyncSendReport, _ permit: SyncPermit, under authority: any SyncTransportAuthority) async throws {
        guard !report.unread.isEmpty else { return }
        let answers = try await records(Array(report.unread), in: permit.libraryID, under: authority)
        try authority.checked { report.resolve(answers) }
    }

    /// Runs `work` on this transport's engine, and once more on a new one if it returns nil. The
    /// slot may still hold an engine of another transport, which goes on from that one's state.
    private func onEngine<Value: Sendable>(
        _ permit: SyncPermit, limit: Duration, _ work: @escaping @Sendable (SyncEngineHandle) async throws -> Value?
    ) async throws -> (Value, SyncEngineDelegate) {
        for _ in 0..<2 {
            let (value, delegate) = try await slot.run(permit, limit: limit, make: { try makeEngine($0, permit) }) { [position] handle in
                (handle.delegate.position === position ? try await work(handle) : nil, handle.delegate)
            }
            if let value { return (value, delegate) }
            delegate.retire()
        }
        throw SyncTransportError.other
    }

    private func makeEngine(_ delivery: SyncEngineDelivery, _ permit: SyncPermit) throws -> SyncEngineHandle {
        func make() throws -> SyncEngineHandle {
            let delegate = SyncEngineDelegate(position: position, delivery: delivery, permit: permit)
            return SyncEngineHandle(engine: try cloudKit.makeEngine(state: position.state, delegate: delegate), delegate: delegate)
        }
        do { return try make() } catch where position.state != nil {
            // A state that no engine can start from is as good as none: the whole zone is read.
            position.state = nil
            return try make()
        }
    }

    // MARK: Plain operations

    public func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                             permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        let account = try permit.accountPermit(for: zone)
        return try await call(account) {
            var seen = Set<SyncRecordName>()
            var rest = names.filter { seen.insert($0).inserted }[...]
            var records: [SyncRecordName: SyncFetchedRecord] = [:]
            while !rest.isEmpty {
                let next = Array(rest.prefix(SyncOutboundBatch.maximumRecordCount))
                rest = rest.dropFirst(next.count)
                let answers = try await self.plain(account) { try await self.records(next, in: zone, under: $0) }
                for (name, answer) in answers { records[name] = try answer.get() }
            }
            return records
        }
    }

    /// One operation. A name that CloudKit says has no record is nil; every name has an answer.
    private func records(_ names: [SyncRecordName], in library: SyncID,
                         under authority: any SyncTransportAuthority) async throws -> [SyncRecordName: Result<SyncFetchedRecord?, any Error>] {
        let zoneID = CKRecordZone.ID(library: library)
        let operation = CKFetchRecordsOperation(recordIDs: names.map { CKRecord.ID(recordName: $0.text, zoneID: zoneID) })
        let results: [CKRecord.ID: Result<CKRecord, any Error>] = try await cloudKit.results(
            of: operation, under: authority, limit: SyncTransportDeadline.standard
        ) { item, done in
            operation.perRecordResultBlock = item
            operation.fetchRecordsResultBlock = done
        }
        let answers = Dictionary(results.map { ($0.key.recordName, $0.value) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(uniqueKeysWithValues: names.map { name in
            (name, Result {
                do { return try SyncRecordMapping.fetched(try (answers[name.text] ?? .failure(SyncTransportError.other)).get()) }
                catch where CloudKitErrorMapping.isUnknownItem(error) { return nil }
            })
        })
    }

    public func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                         sink: any SyncInboundSink) async throws(SyncTransportError) {
        try await call(permit) {
            var completion = SyncFetchCompletion(.scan)
            var token: CKServerChangeToken?
            var moreComing = true
            // One operation, with its own deadline, for each page. A scan keeps no position, so
            // under one deadline for all of it a large library could never be read on a slow link.
            while moreComing {
                do {
                    let page = try await self.plain(permit, limit: limit) { [token] attempt in
                        try await self.scanPage(of: zone, after: token, permit, limit, attempt, sink)
                    }
                    for error in page.failures { completion.record(.recordFailed(error)) }
                    completion.record(.page(nil))
                    token = page.token
                    moreComing = page.moreComing
                } catch where token != nil && SyncErrorMapping.isTokenExpired(error) {
                    token = nil
                    completion = SyncFetchCompletion(.scan)
                }
            }
            completion.record(.zoneFetched(nil))
            if let failure = completion.failure(callError: nil) { throw failure }
        }
    }

    private struct ScannedPage: Sendable {
        let token: CKServerChangeToken
        let moreComing: Bool
        let failures: [SyncTransportError]
    }

    private func scanPage(of library: SyncID, after token: CKServerChangeToken?, _ permit: SyncAccountPermit, _ limit: Duration,
                          _ attempt: SyncTransportAttempt, _ sink: any SyncInboundSink) async throws -> ScannedPage {
        let zoneID = CKRecordZone.ID(library: library)
        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zoneID],
            configurationsByRecordZoneID: [zoneID: .init(previousServerChangeToken: token)]
        )
        operation.fetchAllChanges = false
        let records = OSAllocatedUnfairLock(initialState: [Result<CKRecord, any Error>]())
        let deletions = OSAllocatedUnfairLock(initialState: [String]())
        operation.recordWasChangedBlock = { _, result in records.withLock { $0.append(result) } }
        operation.recordWithIDWasDeletedBlock = { id, _ in deletions.withLock { $0.append(id.recordName) } }
        let zones: [CKRecordZone.ID: Result<(serverChangeToken: CKServerChangeToken, clientChangeTokenData: Data?, moreComing: Bool), any Error>]
            = try await cloudKit.results(of: operation, under: attempt, limit: limit) { item, done in
                operation.recordZoneFetchResultBlock = item
                operation.fetchRecordZoneChangesResultBlock = done
            }
        guard let result = zones.first(where: { $0.key.zoneName == zoneID.zoneName })?.value else { throw SyncTransportError.other }
        let zone = try result.get()
        var page = SyncInboundPage(records: [], deletions: deletions.withLock { $0 })
        var failures: [SyncTransportError] = []
        for result in records.withLock({ $0 }) {
            do { page.records.append(try SyncRecordMapping.fetched(try result.get())) }
            catch { failures.append(SyncErrorMapping.transportError(for: error, permit: permit)) }
        }
        try attempt.checked {
            if !page.records.isEmpty || !page.deletions.isEmpty { try sink.stage(page) }
        }
        return ScannedPage(token: zone.serverChangeToken, moreComing: zone.moreComing, failures: failures)
    }

    public func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        let account = try permit.accountPermit(for: zone)
        try await call(account) {
            let operation = CKModifyRecordZonesOperation(recordZonesToSave: [CKRecordZone(zoneID: CKRecordZone.ID(library: zone))])
            let _: CKRecordZone = try await self.single(operation, account) { item, done in
                operation.perRecordZoneSaveBlock = item
                operation.modifyRecordZonesResultBlock = done
            }
        }
    }

    public func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        let account = try permit.accountPermit(for: zone)
        try await call(account) {
            let operation = CKModifyRecordZonesOperation(recordZoneIDsToDelete: [CKRecordZone.ID(library: zone)])
            do {
                try await self.single(operation, account) { item, done in
                    operation.perRecordZoneDeleteBlock = item
                    operation.modifyRecordZonesResultBlock = done
                }
            } catch where CloudKitErrorMapping.isZoneMissing(error) || CloudKitErrorMapping.isUnknownItem(error) {}
        }
    }

    public func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] {
        try await call(permit) { try await self.zones(permit) }
    }

    private func zones(_ permit: SyncAccountPermit) async throws -> [SyncID] {
        let operation = CKFetchRecordZonesOperation.fetchAllRecordZonesOperation()
        let zones: [CKRecordZone.ID: Result<CKRecordZone, any Error>] = try await plain(permit) { attempt in
            try await self.cloudKit.results(of: operation, under: attempt, limit: SyncTransportDeadline.standard) { item, done in
                operation.perRecordZoneResultBlock = item
                operation.fetchRecordZonesResultBlock = done
            }
        }
        return try zones.compactMap { id, result in
            guard let library = SyncID(zoneName: id.zoneName) else { return nil }
            _ = try result.get()
            return library
        }.sorted()
    }

    // MARK: Subscription

    /// Once for each engine, after its first complete fetch, and again after the next one if it
    /// failed. The fetch does not wait for it.
    private func checkSubscription(of engine: SyncEngineDelegate, _ permit: SyncAccountPermit) {
        lock.lock()
        defer { lock.unlock() }
        guard subscribedEngine !== engine else { return }
        subscribedEngine = engine
        Task {
            do { try await call(permit) { try await self.ensureSubscription(permit) } } catch {
                lock.withLock { if subscribedEngine === engine { subscribedEngine = nil } }
            }
        }
    }

    /// Saves the subscription only when CloudKit answers that there is none. An existing one is
    /// neither compared nor replaced.
    private func ensureSubscription(_ permit: SyncAccountPermit) async throws {
        let look = CKFetchSubscriptionsOperation(subscriptionIDs: [SyncSubscription.id])
        do {
            let _: CKSubscription = try await single(look, permit) { item, done in
                look.perSubscriptionResultBlock = item
                look.fetchSubscriptionsResultBlock = done
            }
        } catch where CloudKitErrorMapping.isUnknownItem(error) {
            let save = CKModifySubscriptionsOperation(subscriptionsToSave: [SyncSubscription.make()])
            let _: CKSubscription = try await single(save, permit) { item, done in
                save.perSubscriptionSaveBlock = item
                save.modifySubscriptionsResultBlock = done
            }
        }
    }

    // MARK: Calls

    public func cancelAll() {
        for cancel in lock.withLock({ Array(cancels.values) }) { cancel() }
    }

    /// Runs one call of the seam in a task of its own, which `cancelAll` and the caller's
    /// cancellation reach whichever of its operations runs.
    private func call<Value: Sendable>(_ permit: SyncAccountPermit,
                                       _ work: @escaping @Sendable () async throws -> Value) async throws(SyncTransportError) -> Value {
        guard !Task.isCancelled else { throw .cancelled }
        let task = Task { try await work() }
        let id = UUID()
        lock.withLock { cancels[id] = { task.cancel() } }
        defer { lock.withLock { cancels[id] = nil } }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch { throw SyncErrorMapping.transportError(for: error, permit: permit) }
    }

    /// One plain operation as one attempt.
    private func plain<Value: Sendable>(
        _ permit: SyncAccountPermit, limit: Duration = SyncTransportDeadline.standard,
        _ work: @escaping @Sendable (SyncTransportAttempt) async throws -> Value
    ) async throws -> Value {
        guard !slot.isStuck else { throw SyncTransportError.notResponding }
        let attempt = SyncTransportAttempt(permit)
        do {
            return try await deadline.run(attempt, limit: limit) {
                let value = try await work(attempt)
                return try attempt.checked { value }
            }
        } catch let stop as SyncTransportAttempt.Stopped { throw stop.reason }
    }

    /// A plain operation on one item.
    private func single<Key: Hashable & Sendable, Value: Sendable>(
        _ operation: CKDatabaseOperation, _ permit: SyncAccountPermit,
        _ connect: @escaping @Sendable (@escaping @Sendable (Key, Result<Value, any Error>) -> Void,
                                        @escaping @Sendable (Result<Void, any Error>) -> Void) -> Void
    ) async throws -> Value {
        try await plain(permit) { attempt in
            let results = try await self.cloudKit.results(of: operation, under: attempt, limit: SyncTransportDeadline.standard, connect)
            guard let result = results.values.first else { throw SyncTransportError.other }
            return try result.get()
        }
    }
}
