import CloudKit
import Foundation

/// What the transport takes from a `CKSyncEngine.Event`, whose cases tests cannot construct.
enum SyncEngineEvent {
    /// The state as the sink stores it, or why it could not be encoded.
    case stateUpdate(Result<Data, any Error>)
    case accountChange(AccountChange)
    case databaseChanges(modified: [CKRecordZone.ID], deleted: [CKRecordZone.ID])
    case page(records: [CKRecord], deletions: [CKRecord.ID])
    case zoneFetched(CKRecordZone.ID, (any Error)?)
    case didFetch
    case sent(saves: [(CKRecord.ID, Result<CKRecord, any Error>)], deletions: [(CKRecord.ID, Result<Void, any Error>)])

    enum AccountChange {
        case signIn(CKRecord.ID)
        case switchAccounts(CKRecord.ID)
        case signOut
    }
}

/// Where the engines of one transport go on from in one library, and who commits for them. Under
/// the gate lock.
final class SyncEnginePosition: @unchecked Sendable {
    /// The last committed transport state.
    var state: Data?
    /// The sink of the last fetch. Before one, the sink the transport was made with, if it was made
    /// with a state of this library. Weak, because a sink usually owns its transport.
    weak var sink: (any SyncInboundSink)?

    init(state: Data? = nil, sink: (any SyncInboundSink)? = nil) {
        self.state = state
        self.sink = sink
    }
}

/// What one fetch was told. Under the gate lock.
final class SyncFetchReport: @unchecked Sendable {
    let sink: any SyncInboundSink
    fileprivate(set) var completion = SyncFetchCompletion(.fetch)
    fileprivate(set) var isTokenExpired = false
    fileprivate(set) var didFetch = false
    /// What the zone ended with, as CloudKit said it.
    fileprivate(set) var zoneError: (any Error)?
    /// The names that its pages had, if it reads the zone from no state (`SyncFetchExtent`).
    fileprivate var named: Set<String>?

    init(sink: any SyncInboundSink) { self.sink = sink }
}

/// How a fetch that reported no failure ended.
enum SyncEngineFetchEnd: Sendable {
    case complete(SyncFetchExtent)
    /// Nothing the engine has reported so far says that the zone exists.
    case zoneNotSeen
    /// The transport state no longer serves. The next engine reads the whole zone.
    case tokenExpired
}

/// Commits what an engine delivers, and hands it the batch of the running send. Everything happens
/// inside `delivery.checked`, so a retired engine has no effect. It never holds the engine.
final class SyncEngineDelegate: @unchecked Sendable {
    let position: SyncEnginePosition
    let delivery: SyncEngineDelivery
    private let zoneID: CKRecordZone.ID
    /// The engine is retired before another permit's epoch or account.
    private let permit: SyncAccountPermit
    // Under the gate lock.
    private var fetch: SyncFetchReport?
    private var send: SyncSendReport?
    /// Whether the committed state, or this engine, has read the zone. Until then no state is
    /// committed: the next engine would find no changes and take a missing zone for an empty one.
    private var hasSeenZone: Bool

    /// Called under the gate lock, by the engine slot.
    init(position: SyncEnginePosition, delivery: SyncEngineDelivery, permit: SyncPermit) {
        self.position = position
        self.delivery = delivery
        self.permit = permit.accountPermit
        zoneID = CKRecordZone.ID(library: permit.libraryID)
        hasSeenZone = position.state != nil
    }

    /// After this the engine slot builds a new engine.
    func retire() { commit { throw SyncTransportError.other } }

    // MARK: Calls

    func begin(_ report: SyncFetchReport) throws {
        try delivery.checked {
            fetch = report
            // An engine that has had a page goes on after it, even if no state was committed yet.
            if !hasSeenZone { report.named = [] }
            position.sink = report.sink
        }
    }

    /// `result` is what the call returned or threw. Throws why the fetch was incomplete.
    func end(_ report: SyncFetchReport, _ result: Result<Void, any Error>) throws -> SyncEngineFetchEnd {
        try delivery.checked { fetch = nil }
        let callError = result.failure
        if report.isTokenExpired || callError.map(SyncErrorMapping.isTokenExpired) == true {
            try delivery.checked {
                position.state = nil
                hasSeenZone = false
            }
            return .tokenExpired
        }
        if let failure = report.completion.failure(callError: callError.map(SyncErrorMapping.transportError)) { throw failure }
        // Without an account the engine can return at once, having fetched nothing.
        guard report.didFetch else { throw SyncTransportError.other }
        return try delivery.checked { hasSeenZone ? .complete(report.named.map(SyncFetchExtent.wholeZone) ?? .changes) : .zoneNotSeen }
    }

    func begin(_ report: SyncSendReport, _ batch: CKSyncEngine.RecordZoneChangeBatch) throws {
        try delivery.checked {
            report.batch = batch
            send = report
        }
    }

    func endSend() throws { try delivery.checked { send = nil } }

    /// For what a call throws, before anything else is made of it.
    func observe(_ error: (any Error)?) { delivery.observe(error, permit) }

    // MARK: Engine

    func handle(_ event: SyncEngineEvent) {
        switch event {
        case .stateUpdate(let state):
            commit {
                let state = try state.get()
                guard hasSeenZone else { return }
                guard let sink = fetch?.sink ?? position.sink else { throw SyncTransportError.other }
                try sink.saveTransportState(state)
                position.state = state
            }
        case .accountChange(let change):
            // Every engine without a state reports the sign-in of the user it finds.
            if case .signIn(let user) = change, user.recordName == permit.userRecordName { return }
            permit.send.access.serialized {
                // Also when the gate closed over the change before the engine reported it.
                position.state = nil
                observe(CKError(.notAuthenticated))
            }
        case .databaseChanges(_, let deleted):
            // Also of a zone that exists again. The state that covers the deletion is not committed:
            // the next fetch reports it again.
            guard deleted.contains(where: isLibrary) else { return }
            commit { throw SyncTransportError.zoneMissing }
        case .page(let records, let deletions):
            handlePage(records, deletions)
        case .zoneFetched(let zone, let error):
            observe(error)
            guard isLibrary(zone) else { return }
            commit {
                let failure = error.map(SyncErrorMapping.transportError)
                if failure == .zoneMissing { throw SyncTransportError.zoneMissing }
                if let error, SyncErrorMapping.isTokenExpired(error) { fetch?.isTokenExpired = true }
                if failure == nil { hasSeenZone = true }
                fetch?.zoneError = error
                fetch?.completion.record(.zoneFetched(failure))
            }
        case .didFetch:
            commit { fetch?.didFetch = true }
        case .sent(let saves, let deletions):
            permit.send.access.serialized {
                commit { send?.record(saves: saves, deletions: deletions) }
                for error in saves.map(\.1.failure) + deletions.map(\.1.failure) { observe(error) }
            }
        }
    }

    private func handlePage(_ records: [CKRecord], _ deletions: [CKRecord.ID]) {
        let changes = records.filter { isLibrary($0.recordID.zoneID) }
        let deleted = deletions.filter { isLibrary($0.zoneID) }
        // The engine has an empty page for an empty zone, but it names no zone.
        guard !changes.isEmpty || !deleted.isEmpty else { return }
        // Reads the assets, so not under the lock.
        let page = Result { SyncInboundPage(records: try changes.map(SyncRecordMapping.fetched), deletions: deleted.map(\.recordName)) }
        commit {
            let page = try page.get()
            guard let sink = fetch?.sink ?? position.sink else { throw SyncTransportError.other }
            try sink.stage(page)
            hasSeenZone = true
            fetch?.named?.formUnion(page.names)
            fetch?.completion.record(.page(nil))
        }
    }

    /// The running send's batch, the first time. The engine asks until it gets none.
    func nextBatch() -> CKSyncEngine.RecordZoneChangeBatch? {
        try? delivery.checked { send?.takeBatch() }
    }

    private func isLibrary(_ zone: CKRecordZone.ID) -> Bool { zone.zoneName == zoneID.zoneName }

    /// An error retires the engine, which must not go on past something it dropped.
    private func commit(_ body: () throws -> Void) { try? delivery.checked(body) }
}

extension SyncEngineDelegate: CKSyncEngineDelegate {
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        if let event = SyncEngineEvent(event) { handle(event) }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        nextBatch()
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                 syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs([zoneID])
        return options
    }
}

private extension SyncEngineEvent {
    /// Nil for an event that the transport does not need.
    init?(_ event: CKSyncEngine.Event) {
        switch event {
        case .stateUpdate(let update):
            self = .stateUpdate(Result { try JSONEncoder().encode(update.stateSerialization) })
        case .accountChange(let change):
            switch change.changeType {
            case .signIn(let user): self = .accountChange(.signIn(user))
            case .switchAccounts(_, let user): self = .accountChange(.switchAccounts(user))
            case .signOut: self = .accountChange(.signOut)
            @unknown default: self = .accountChange(.signOut)
            }
        case .fetchedDatabaseChanges(let changes):
            self = .databaseChanges(modified: changes.modifications.map(\.zoneID), deleted: changes.deletions.map(\.zoneID))
        case .fetchedRecordZoneChanges(let changes):
            self = .page(records: changes.modifications.map(\.record), deletions: changes.deletions.map(\.recordID))
        case .didFetchRecordZoneChanges(let zone):
            self = .zoneFetched(zone.zoneID, zone.error)
        case .didFetchChanges:
            self = .didFetch
        case .sentRecordZoneChanges(let sent):
            self = .sent(
                saves: sent.savedRecords.map { ($0.recordID, .success($0)) }
                    + sent.failedRecordSaves.map { ($0.record.recordID, .failure($0.error)) },
                deletions: sent.deletedRecordIDs.map { ($0, .success(())) }
                    + sent.failedRecordDeletes.map { ($0.key, .failure($0.value)) }
            )
        case .willFetchChanges, .willFetchRecordZoneChanges, .willSendChanges, .didSendChanges, .sentDatabaseChanges:
            return nil
        @unknown default:
            return nil
        }
    }
}
