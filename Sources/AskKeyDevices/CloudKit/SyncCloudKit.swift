import CloudKit
import Foundation
import os

/// What the sync transport needs a network for, so that tests can stand in for it: the database
/// that runs plain operations, and the engine.
protocol SyncCloudKit: Sendable {
    func add(_ operation: CKDatabaseOperation)
    /// Throws when `state` is not one that an engine can start from. The caller keeps `delegate`.
    func makeEngine(state: Data?, delegate: SyncEngineDelegate) throws -> any SyncCloudKitEngine
}

/// The calls the transport makes on `CKSyncEngine`.
protocol SyncCloudKitEngine: AnyObject, Sendable {
    func fetchChanges(_ options: CKSyncEngine.FetchChangesOptions) async throws
    func sendChanges(_ options: CKSyncEngine.SendChangesOptions) async throws
    func cancelOperations() async
    func setHasPendingUntrackedChanges(_ hasChanges: Bool)
}

extension CKSyncEngine: SyncCloudKitEngine {
    func setHasPendingUntrackedChanges(_ hasChanges: Bool) { state.hasPendingUntrackedChanges = hasChanges }
}

/// A real container's private database. Like `CloudKitContainerService`, it is created only from an
/// identifier the caller passes in, never from `CKContainer.default()`.
final class SyncCloudKitContainer: SyncCloudKit, @unchecked Sendable {
    private let database: CKDatabase

    init(containerIdentifier: String) {
        database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    func add(_ operation: CKDatabaseOperation) { database.add(operation) }

    func makeEngine(state: Data?, delegate: SyncEngineDelegate) throws -> any SyncCloudKitEngine {
        let state = try state.map { try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: state, delegate: delegate)
        configuration.automaticallySync = false
        configuration.subscriptionID = SyncSubscription.id
        return CKSyncEngine(configuration)
    }
}

extension CKOperation.Configuration {
    /// The inbox has its own values, in `CloudKitContainerService.configure`.
    static func sync(limit: Duration) -> CKOperation.Configuration {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = limit / .seconds(1)
        return configuration
    }
}

extension CKOperationGroup {
    /// Carries the timeouts into the engine's own operations.
    static func sync(limit: Duration) -> CKOperationGroup {
        let group = CKOperationGroup()
        group.defaultConfiguration = .sync(limit: limit)
        return group
    }
}

extension CKRecordZone.ID {
    convenience init(library: SyncID) {
        self.init(zoneName: library.zoneName, ownerName: CKCurrentUserDefaultName)
    }
}

/// The right of a plain operation, or of an engine's call, to have an effect.
protocol SyncTransportAuthority: Sendable {
    func checked<T>(_ body: () throws -> T) throws -> T
}

extension SyncTransportAttempt: SyncTransportAuthority {}
extension SyncEngineDelivery: SyncTransportAuthority {}

extension SyncCloudKit {
    /// Runs one operation, which starts only under `authority` and is cancelled with its task.
    /// Returns what it reported for each item, and throws if it failed as a whole.
    func results<Key: Hashable & Sendable, Value: Sendable>(
        of operation: CKDatabaseOperation, under authority: any SyncTransportAuthority, limit: Duration,
        _ connect: (@escaping @Sendable (Key, Result<Value, any Error>) -> Void,
                    @escaping @Sendable (Result<Void, any Error>) -> Void) -> Void
    ) async throws -> [Key: Result<Value, any Error>] {
        operation.configuration = .sync(limit: limit)
        operation.qualityOfService = .userInitiated
        let items = OSAllocatedUnfairLock(initialState: [Key: Result<Value, any Error>]())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connect({ key, result in items.withLock { $0[key] = result } }, { result in
                    // A partial failure is in the items.
                    if case .failure(let error) = result, (error as? CKError)?.code != .partialFailure {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: items.withLock { $0 })
                    }
                })
                do { try authority.checked { add(operation) } } catch { continuation.resume(throwing: error) }
            }
        } onCancel: { operation.cancel() }
    }
}
