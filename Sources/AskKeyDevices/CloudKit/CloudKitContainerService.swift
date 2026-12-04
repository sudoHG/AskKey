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

    func accountStatus() async throws -> CKAccountStatus {
        try await container.accountStatus()
    }

    func userRecordName() async throws -> String {
        try await container.userRecordID().recordName
    }

    func zoneExists(_ zoneID: CKRecordZone.ID) async throws -> Bool {
        do {
            _ = try await database.recordZone(for: zoneID)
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
            operation.modifyRecordZonesResultBlock = { result in
                continuation.resume(with: result.mapError { error in
                    (error as? CKError)?.partialErrorsByItemID?.values.first ?? error
                })
            }
            do { try submission.submit { database.add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func fetchSubscriptions(_ ids: [CKSubscription.ID]) async throws -> [CKSubscription.ID: Result<CKSubscription, Error>] {
        do {
            return try await database.subscriptions(for: ids)
        } catch let error as CKError where error.code == .partialFailure {
            var results: [CKSubscription.ID: Result<CKSubscription, Error>] = [:]
            for (key, itemError) in error.partialErrorsByItemID ?? [:] {
                if let id = key as? CKSubscription.ID { results[id] = .failure(itemError) }
            }
            return results
        }
    }

    func saveSubscription(_ subscription: CKSubscription, submission: CloudKitRecordSubmission) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let operation = CKModifySubscriptionsOperation(subscriptionsToSave: [subscription])
            operation.modifySubscriptionsResultBlock = { result in
                continuation.resume(with: result.mapError { error in
                    (error as? CKError)?.partialErrorsByItemID?[subscription.subscriptionID] ?? error
                })
            }
            do { try submission.submit { database.add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func deleteSubscriptions(_ ids: [CKSubscription.ID], submission: CloudKitRecordSubmission) async throws -> [CKSubscription.ID: Result<Void, Error>] {
        try await withCheckedThrowingContinuation { continuation in
            let results = OSAllocatedUnfairLock(initialState: [CKSubscription.ID: Result<Void, Error>]())
            let operation = CKModifySubscriptionsOperation(subscriptionIDsToDelete: ids)
            operation.perSubscriptionDeleteBlock = { id, result in results.withLock { $0[id] = result } }
            operation.modifySubscriptionsResultBlock = { result in
                if case .failure(let error) = result, (error as? CKError)?.code != .partialFailure {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: results.withLock { $0 })
                }
            }
            do { try submission.submit { database.add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func createRecord(_ record: CKRecord, submission: CloudKitRecordSubmission) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let operation = CKModifyRecordsOperation(recordsToSave: [record])
            operation.savePolicy = .ifServerRecordUnchanged
            operation.isAtomic = false
            operation.modifyRecordsResultBlock = { result in
                continuation.resume(with: result.mapError { error in
                    (error as? CKError)?.partialErrorsByItemID?[record.recordID] ?? error
                })
            }
            do { try submission.submit { database.add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func deleteRecords(_ ids: [CKRecord.ID], submission: CloudKitRecordSubmission) async throws -> [CKRecord.ID: Result<Void, Error>] {
        try await withCheckedThrowingContinuation { continuation in
            let results = OSAllocatedUnfairLock(initialState: [CKRecord.ID: Result<Void, Error>]())
            let operation = CKModifyRecordsOperation(recordIDsToDelete: ids)
            operation.isAtomic = false
            operation.perRecordDeleteBlock = { id, result in results.withLock { $0[id] = result } }
            operation.modifyRecordsResultBlock = { result in
                if case .failure(let error) = result, (error as? CKError)?.code != .partialFailure {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: results.withLock { $0 })
                }
            }
            do { try submission.submit { database.add(operation) } }
            catch { continuation.resume(throwing: error) }
        }
    }

    func fetchRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        do {
            return try await database.configuredWith(configuration: configuration) { database in
                try await database.records(for: ids)
            }
        } catch let error as CKError where error.code == .partialFailure {
            var results: [CKRecord.ID: Result<CKRecord, Error>] = [:]
            for (key, itemError) in error.partialErrorsByItemID ?? [:] {
                if let id = key as? CKRecord.ID { results[id] = .failure(itemError) }
            }
            return results
        }
    }

    func fetchChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges {
        var serverToken: CKServerChangeToken?
        if let token {
            guard let decoded = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token) else {
                throw CKError(.changeTokenExpired)
            }
            serverToken = decoded
        }
        let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: serverToken)
        var records: [CKRecord] = []
        var failed: [CKRecord.ID] = []
        for (recordID, result) in changes.modificationResultsByID {
            switch result {
            case .success(let modification): records.append(modification.record)
            case .failure: failed.append(recordID)
            }
        }
        records.sort { lhs, rhs in
            (lhs.creationDate ?? .distantPast, lhs.recordID.recordName) < (rhs.creationDate ?? .distantPast, rhs.recordID.recordName)
        }
        let tokenData = try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
        return CloudKitZoneChanges(records: records, failedRecordIDs: failed, token: tokenData, moreComing: changes.moreComing)
    }

}
