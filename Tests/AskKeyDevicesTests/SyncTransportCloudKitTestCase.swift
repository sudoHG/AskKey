@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// A transport with its gate and its sink, on a scripted CloudKit and a manual clock.
class SyncTransportCloudKitTestCase: XCTestCase {
    final class Sink: SyncInboundSink, @unchecked Sendable {
        var log: [String] = []
        var onStage: () throws -> Void = {}
        func stage(_ page: SyncInboundPage) throws {
            try onStage()
            log += page.records.map(\.name) + page.deletions.map { "-" + $0 }
        }
        func saveTransportState(_ state: Data) throws { log.append("state " + String(decoding: state, as: UTF8.self)) }
    }

    final class Mac: @unchecked Sendable {
        let access = DeviceUpgradeAccess(enabled: true)
        let transport: CKSyncEngineSyncTransport
        let sink = Sink()
        /// What the last fetch read, if it was complete.
        private(set) var extent: SyncFetchExtent?

        init(_ cloudKit: FakeSyncCloudKit, _ slot: SyncEngineSlot<SyncEngineHandle>, _ clock: ManualAwakeClock, uploads: URL, state: String?) {
            transport = CKSyncEngineSyncTransport(cloudKit: cloudKit, state: state.map { (SyncSample.library, Data($0.utf8)) }, sink: sink,
                                                  uploads: uploads, slot: slot, deadline: SyncTransportDeadline(clock: clock))
        }

        func permit(_ library: SyncID = SyncSample.library) throws -> SyncPermit {
            SyncPermit(try access.permit(), libraryID: library, userRecordName: "synthetic-account")
        }

        var isGateOpen: Bool { (try? permit()) != nil }

        /// Nil when the fetch was complete.
        func fetch(_ library: SyncID = SyncSample.library) async throws -> SyncTransportError? {
            extent = nil
            do {
                extent = try await transport.fetch(zone: library, permit: permit(library), sink: sink)
                return nil
            } catch { return error as? SyncTransportError ?? .other }
        }

        func send(_ batch: SyncOutboundBatch, _ library: SyncID = SyncSample.library) async throws -> [SyncRecordName: SyncSendOutcome] {
            await transport.send(batch, permit: try permit(library))
        }
    }

    typealias Engine = FakeSyncCloudKit.Engine
    let items = SyncSample.items
    let cloudKit = FakeSyncCloudKit()
    let clock = ManualAwakeClock()
    lazy var slot = SyncEngineSlot<SyncEngineHandle>(deadline: SyncTransportDeadline(clock: clock))
    lazy var uploads = syncTestDirectory()
    lazy var mac = makeMac()

    func makeMac(state: String? = "0") -> Mac { Mac(cloudKit, slot, clock, uploads: uploads, state: state) }

    override func setUp() {
        // The subscription exists, unless a test says otherwise.
        cloudKit.onOperation = { Self.answerSubscription($0, .success(SyncSubscription.make())) }
        // A call that never returns must fail the run, not hang it.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(60))
            fatalError("a call is still running")
        }
        addTeardownBlock { watchdog.cancel() }
    }

    static func state(_ text: String) -> SyncEngineEvent { .stateUpdate(.success(Data(text.utf8))) }
    static func page(_ names: SyncRecordName...) -> SyncEngineEvent {
        .page(records: names.map { SyncSample.record($0) }, deletions: [])
    }
    static let zoneRead = SyncEngineEvent.zoneFetched(SyncSample.zone, nil)
    static let signedIn = SyncEngineEvent.accountChange(.signIn(CKRecord.ID(recordName: "synthetic-account")))
    static func untilCancelled() async { while !Task.isCancelled { await Task.yield() } }

    @discardableResult
    static func answerSubscription(_ operation: CKDatabaseOperation, _ result: Result<CKSubscription, any Error>) -> Bool {
        guard let operation = operation as? CKFetchSubscriptionsOperation else { return false }
        operation.perSubscriptionResultBlock?("askkey_sync", result)
        operation.fetchSubscriptionsResultBlock?(.success(()))
        return true
    }

    static func answerRead(_ operation: CKDatabaseOperation, _ answer: (CKRecord.ID) -> Result<CKRecord, any Error>) {
        guard let operation = operation as? CKFetchRecordsOperation else { return }
        for id in operation.recordIDs ?? [] { operation.perRecordResultBlock?(id, answer(id)) }
        operation.fetchRecordsResultBlock?(.success(()))
    }

    static func answerZones(_ operation: CKDatabaseOperation, _ zones: [CKRecordZone.ID]) {
        guard let operation = operation as? CKFetchRecordZonesOperation else { return }
        for id in zones { operation.perRecordZoneResultBlock?(id, .success(CKRecordZone(zoneID: id))) }
        operation.fetchRecordZonesResultBlock?(.success(()))
    }

    func outcomes(_ names: [SyncRecordName], _ outcome: SyncSendOutcome) -> [SyncRecordName: SyncSendOutcome] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, outcome) })
    }
}

/// For what a `@Sendable` script hands to its test.
final class Box<Value>: @unchecked Sendable { var value: Value? }
