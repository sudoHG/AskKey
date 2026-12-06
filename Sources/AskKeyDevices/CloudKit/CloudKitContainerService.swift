import CloudKit
import Foundation
import os

/// `CloudKitInboxService` over a real container's private database. It is
/// created only from an identifier the caller passes in, never from
/// `CKContainer.default()`: creating a container terminates an app that
/// lacks the entitlement, so Debug, E2E and CI builds never create one.
final class CloudKitContainerService: CloudKitInboxService, @unchecked Sendable {
    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    init(containerIdentifier: String) {
        container = CKContainer(identifier: containerIdentifier)
    }

    /// At CloudKit's default quality of service an operation is discretionary: the system may
    /// hold it for minutes, with a resource timeout of seven days, while the poll that waits
    /// for it blocks every later fetch. Device messages are user-visible, so every operation
    /// runs at user-initiated priority and fails after a bounded wait; the next poll retries.
    static let requestTimeout: TimeInterval = 30
    static let resourceTimeout: TimeInterval = 60

    static func configure(_ operation: CKOperation) {
        let configuration: CKOperation.Configuration = operation.configuration ?? CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        operation.configuration = configuration
        operation.qualityOfService = .userInitiated
    }

    /// `CKDatabase.add` also sets the operation's container to this database's.
    private func add(_ operation: CKDatabaseOperation) {
        Self.configure(operation)
        database.add(operation)
    }

    func accountStatus() async throws -> CKAccountStatus {
        try await container.accountStatus()
    }

    func userRecordName() async throws -> String {
        try await container.userRecordID().recordName
    }

    func zoneExists(_ zoneID: CKRecordZone.ID, submission: CloudKitRecordSubmission) async throws -> Bool {
        let op = CKFetchRecordZonesOperation(recordZoneIDs: [zoneID])
        do {
            let zones = try await collect(op, submission: submission) { item, done in
                op.perRecordZoneResultBlock = item
                op.fetchRecordZonesResultBlock = done
            }
            guard let result = zones.first(where: { $0.key.zoneName == zoneID.zoneName })?.value else { throw CKError(.internalError) }
            _ = try result.get()
            return true
        } catch let error where CloudKitErrorMapping.isZoneMissing(error) || CloudKitErrorMapping.isUnknownItem(error) {
            return false
        }
    }

    func saveZone(_ zoneID: CKRecordZone.ID, submission: CloudKitRecordSubmission) async throws {
        try await modifyZone(CKModifyRecordZonesOperation(recordZonesToSave: [CKRecordZone(zoneID: zoneID)]), submission)
    }

    func deleteZone(_ zoneID: CKRecordZone.ID, submission: CloudKitRecordSubmission) async throws {
        try await modifyZone(CKModifyRecordZonesOperation(recordZoneIDsToDelete: [zoneID]), submission)
    }

    private func modifyZone(_ operation: CKModifyRecordZonesOperation, _ submission: CloudKitRecordSubmission) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            operation.perRecordZoneSaveBlock = { _, result in submission.observe(result) }
            operation.perRecordZoneDeleteBlock = { _, result in submission.observe(result) }
            operation.modifyRecordZonesResultBlock = { result in
                submission.observe(result)
                continuation.resume(with: result.mapError { error in
                    (error as? CKError)?.partialErrorsByItemID?.values.first ?? error
                })
            }
            do { try submission.submit { add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func fetchSubscriptions(_ ids: [CKSubscription.ID], submission: CloudKitRecordSubmission) async throws -> [CKSubscription.ID: Result<CKSubscription, Error>] {
        let op = CKFetchSubscriptionsOperation(subscriptionIDs: ids)
        return try await collect(op, submission: submission) { item, done in
            op.perSubscriptionResultBlock = item
            op.fetchSubscriptionsResultBlock = done
        }
    }

    func saveSubscription(_ subscription: CKSubscription, submission: CloudKitRecordSubmission) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let operation = CKModifySubscriptionsOperation(subscriptionsToSave: [subscription])
            operation.perSubscriptionSaveBlock = { _, result in submission.observe(result) }
            operation.modifySubscriptionsResultBlock = { result in
                submission.observe(result)
                continuation.resume(with: result.mapError { error in
                    (error as? CKError)?.partialErrorsByItemID?[subscription.subscriptionID] ?? error
                })
            }
            do { try submission.submit { add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func deleteSubscriptions(_ ids: [CKSubscription.ID], submission: CloudKitRecordSubmission) async throws -> [CKSubscription.ID: Result<Void, Error>] {
        let op = CKModifySubscriptionsOperation(subscriptionIDsToDelete: ids)
        return try await collect(op, submission: submission) { item, done in
            op.perSubscriptionDeleteBlock = item
            op.modifySubscriptionsResultBlock = done
        }
    }

    func createRecord(_ record: CKRecord, submission: CloudKitRecordSubmission) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let operation = CKModifyRecordsOperation(recordsToSave: [record])
            operation.savePolicy = .ifServerRecordUnchanged
            operation.perRecordSaveBlock = { _, result in submission.observe(result) }
            operation.isAtomic = false
            operation.modifyRecordsResultBlock = { result in
                submission.observe(result)
                continuation.resume(with: result.mapError { error in
                    (error as? CKError)?.partialErrorsByItemID?[record.recordID] ?? error
                })
            }
            do { try submission.submit { add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func deleteRecords(_ ids: [CKRecord.ID], submission: CloudKitRecordSubmission) async throws -> [CKRecord.ID: Result<Void, Error>] {
        let op = CKModifyRecordsOperation(recordIDsToDelete: ids)
        op.isAtomic = false
        return try await collect(op, submission: submission) { item, done in
            op.perRecordDeleteBlock = item
            op.modifyRecordsResultBlock = done
        }
    }

    func fetchRecords(_ ids: [CKRecord.ID], submission: CloudKitRecordSubmission) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        let op = CKFetchRecordsOperation(recordIDs: ids)
        return try await collect(op, submission: submission) { item, done in
            op.perRecordResultBlock = item
            op.fetchRecordsResultBlock = done
        }
    }

    private func collect<Key: Hashable, Value>(_ operation: CKDatabaseOperation, submission: CloudKitRecordSubmission,
        configure: (@escaping (Key, Result<Value, Error>) -> Void, @escaping (Result<Void, Error>) -> Void) -> Void
    ) async throws -> [Key: Result<Value, Error>] {
        try await withCheckedThrowingContinuation { continuation in
            let results = OSAllocatedUnfairLock(initialState: [Key: Result<Value, Error>]())
            configure({ id, result in
                submission.observe(result)
                results.withLock { $0[id] = result }
            }, { result in
                submission.observe(result)
                if case .failure(let error) = result {
                    guard let ck = error as? CKError, ck.code == .partialFailure,
                          !CloudKitErrorMapping.isAuthenticationFailure(ck) else {
                        continuation.resume(throwing: error)
                        return
                    }
                    results.withLock { answers in
                        for (key, error) in ck.partialErrorsByItemID ?? [:] {
                            if let id = key as? Key { answers[id] = .failure(error) }
                        }
                    }
                }
                continuation.resume(returning: results.withLock { $0 })
            })
            do { try submission.submit { add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func fetchChanges(in zoneID: CKRecordZone.ID, since token: Data?, submission: CloudKitRecordSubmission) async throws -> CloudKitZoneChanges {
        let configuration = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
        if let token {
            guard let decoded = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token) else {
                throw CKError(.changeTokenExpired)
            }
            configuration.previousServerChangeToken = decoded
        }
        let op = CKFetchRecordZoneChangesOperation(recordZoneIDs: [zoneID], configurationsByRecordZoneID: [zoneID: configuration])
        op.fetchAllChanges = false
        let modifications = OSAllocatedUnfairLock(initialState: [CKRecord.ID: Result<CKRecord, Error>]())
        op.recordWasChangedBlock = { id, result in
            submission.observe(result)
            modifications.withLock { $0[id] = result }
        }
        let zones = try await collect(op, submission: submission) { item, done in
            op.recordZoneFetchResultBlock = item
            op.fetchRecordZoneChangesResultBlock = done
        }
        guard let page = zones.first(where: { $0.key.zoneName == zoneID.zoneName })?.value else { throw CKError(.internalError) }
        let changes = try page.get()
        var records: [CKRecord] = []
        var failed: [CKRecord.ID] = []
        for (recordID, result) in modifications.withLock({ $0 }) {
            switch result {
            case .success(let record): records.append(record)
            case .failure(let error):
                if CloudKitErrorMapping.isAuthenticationFailure(error) { throw error }
                failed.append(recordID)
            }
        }
        records.sort { lhs, rhs in
            (lhs.creationDate ?? .distantPast, lhs.recordID.recordName) < (rhs.creationDate ?? .distantPast, rhs.recordID.recordName)
        }
        let tokenData = try NSKeyedArchiver.archivedData(withRootObject: changes.serverChangeToken, requiringSecureCoding: true)
        return CloudKitZoneChanges(records: records, failedRecordIDs: failed, token: tokenData, moreComing: changes.moreComing)
    }

}
