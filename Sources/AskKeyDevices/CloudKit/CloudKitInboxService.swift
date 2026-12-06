import CloudKit
import Foundation
import os

/// One record save. Retirement and the actual database submission share a lock,
/// so cleanup knows exactly which completions it must wait for.
public final class CloudKitRecordSubmission: Sendable {
    private let retirement: OSAllocatedUnfairLock<Bool>
    private let permit: DeviceSendPermit
    private let removing: DeviceID?
    private let submitted = OSAllocatedUnfairLock(initialState: false)

    init(retirement: OSAllocatedUnfairLock<Bool>, permit: DeviceSendPermit, removing: DeviceID? = nil) {
        self.retirement = retirement
        self.permit = permit
        self.removing = removing
    }

    var wasSubmitted: Bool { submitted.withLock { $0 } }

    /// Inspect per-item and operation failures at the callback, before an
    /// aggregate result can hide an authentication error or resume another task.
    func observe<T>(_ result: Result<T, Error>) {
        if case .failure(let error) = result, CloudKitErrorMapping.isAuthenticationFailure(error) {
            permit.access.reportAuthenticationFailure(in: permit.epoch)
        }
    }

    public func submit<T>(_ add: () throws -> T) throws -> T {
        func submitWhileActive() throws -> T {
            try retirement.withLock { retired in
                try Task.checkCancellation()
                guard retired == (removing != nil) else { throw CancellationError() }
                permit.noteSubmission()
                let result = try add()
                submitted.withLock { $0 = true }
                return result
            }
        }
        if let removing { return try permit.checkedRemoval(of: removing, submitWhileActive) }
        return try permit.checked(submitWhileActive)
    }
}

/// The CloudKit calls the transport makes, on the signed-in account's
/// private database and its container. `CloudKitContainerService` makes
/// them for real; tests stand in for them, so no test creates a container.
/// Each call reports CloudKit's own errors (`CKError`), per item where
/// CloudKit answers per item.
public protocol CloudKitInboxService: Sendable {
    func accountStatus() async throws -> CKAccountStatus
    /// The signed-in account's user record name.
    func userRecordName() async throws -> String

    /// Whether the zone exists; false when CloudKit answers that it does not.
    func zoneExists(_ zoneID: CKRecordZone.ID, submission: CloudKitRecordSubmission) async throws -> Bool
    func saveZone(_ zoneID: CKRecordZone.ID, submission: CloudKitRecordSubmission) async throws
    func deleteZone(_ zoneID: CKRecordZone.ID, submission: CloudKitRecordSubmission) async throws

    /// Each requested subscription, or CloudKit's error for it
    /// (`CKError.unknownItem` when it does not exist). An ID without an
    /// entry got no answer. Throws when the request as a whole failed.
    func fetchSubscriptions(_ ids: [CKSubscription.ID], submission: CloudKitRecordSubmission) async throws -> [CKSubscription.ID: Result<CKSubscription, Error>]
    func saveSubscription(_ subscription: CKSubscription, submission: CloudKitRecordSubmission) async throws
    func deleteSubscriptions(_ ids: [CKSubscription.ID], submission: CloudKitRecordSubmission) async throws -> [CKSubscription.ID: Result<Void, Error>]

    /// Saves a new record without overwriting: a record with the same ID
    /// fails with `CKError.serverRecordChanged`.
    func createRecord(_ record: CKRecord, submission: CloudKitRecordSubmission) async throws
    /// Each record's deletion result; an ID without an entry got no answer.
    func deleteRecords(_ ids: [CKRecord.ID], submission: CloudKitRecordSubmission) async throws -> [CKRecord.ID: Result<Void, Error>]
    /// Fetches records by ID in one request with the user-initiated quality
    /// of service: each record, or CloudKit's error for it
    /// (`CKError.unknownItem` when it does not exist). An ID without an entry
    /// got no answer. Throws when the request as a whole failed.
    func fetchRecords(_ ids: [CKRecord.ID], submission: CloudKitRecordSubmission) async throws -> [CKRecord.ID: Result<CKRecord, Error>]

    /// One batch of the zone's changes since `token`, or from its start when
    /// `token` is nil. An expired or unreadable token fails with
    /// `CKError.changeTokenExpired`, a missing zone with `CKError.zoneNotFound`.
    func fetchChanges(in zoneID: CKRecordZone.ID, since token: Data?, submission: CloudKitRecordSubmission) async throws -> CloudKitZoneChanges
}

/// One batch of record zone changes. Deletions are left out: the inbox only
/// cares about messages that are there.
public struct CloudKitZoneChanges: Sendable {
    /// Added or changed records, oldest first.
    public var records: [CKRecord]
    /// Records CloudKit reported as changed but failed to return.
    public var failedRecordIDs: [CKRecord.ID]
    /// The position after this batch, as opaque bytes.
    public var token: Data
    public var moreComing: Bool

    public init(records: [CKRecord], failedRecordIDs: [CKRecord.ID] = [], token: Data, moreComing: Bool = false) {
        self.records = records
        self.failedRecordIDs = failedRecordIDs
        self.token = token
        self.moreComing = moreComing
    }
}
