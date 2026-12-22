import CloudKit

/// The records of one send, and what became of each. Under the gate lock.
final class SyncSendReport: @unchecked Sendable {
    /// Of the records reported so far. The transport reads it after the call has ended.
    private(set) var outcomes: [SyncRecordName: SyncSendOutcome] = [:]
    /// Records refused over a version with an asset, which CloudKit leaves out of the refusal. They
    /// have no outcome until they are read by name.
    private(set) var unread = Set<SyncRecordName>()
    private let permit: SyncAccountPermit
    private var batch: CKSyncEngine.RecordZoneChangeBatch?

    init(_ batch: CKSyncEngine.RecordZoneChangeBatch, permit: SyncAccountPermit) {
        self.batch = batch
        self.permit = permit
    }

    func takeBatch() -> CKSyncEngine.RecordZoneChangeBatch? {
        defer { batch = nil }
        return batch
    }

    func record(saves: [(CKRecord.ID, Result<CKRecord, any Error>)], deletions: [(CKRecord.ID, Result<Void, any Error>)]) {
        for (id, result) in saves {
            guard let name = SyncRecordName(text: id.recordName) else { continue }
            unread.remove(name)
            switch result {
            case .success(let record): outcomes[name] = .saved(systemFields: SyncRecordMapping.systemFields(of: record))
            case .failure(let error): refuse(name, error)
            }
        }
        for (id, result) in deletions {
            guard let name = SyncRecordName(text: id.recordName) else { continue }
            if case .failure(let error) = result, !CloudKitErrorMapping.isUnknownItem(error) {
                outcomes[name] = .failed(SyncErrorMapping.transportError(for: error, permit: permit))
            } else {
                outcomes[name] = .deleted
            }
        }
    }

    private func refuse(_ name: SyncRecordName, _ error: any Error) {
        guard let conflict = CloudKitErrorMapping.cloudKitError(error), conflict.code == .serverRecordChanged else {
            outcomes[name] = .failed(SyncErrorMapping.transportError(for: error, permit: permit))
            return
        }
        if let record = conflict.serverRecord, record.recordID.recordName == name.text,
           record[.body] != nil, record[.bodyAsset] == nil, let fetched = try? SyncRecordMapping.fetched(record) {
            outcomes[name] = .changedOnServer(fetched)
        } else {
            unread.insert(name)
        }
    }

    /// The answers of a read by name: the record, nil if there is none any more, or an error.
    func resolve(_ answers: [SyncRecordName: Result<SyncFetchedRecord?, any Error>]) {
        for (name, answer) in answers {
            switch answer {
            case .success(let record?): outcomes[name] = .changedOnServer(record)
            case .success(nil): outcomes[name] = .failed(.recordMissing)
            case .failure(let error): outcomes[name] = .failed(SyncErrorMapping.transportError(for: error, permit: permit))
            }
        }
    }
}
