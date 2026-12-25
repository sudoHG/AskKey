@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// How `CKSyncEngineSyncTransport` learns that the account is gone, from an event or from an error,
/// and closes the gate (ADR 0015 → Device-state gate).
final class SyncTransportCloudKitAccountTests: SyncTransportCloudKitTestCase {
    private let denied = CKError(.notAuthenticated)

    /// Only a sign-in of exactly the bound user is none; see the first fetch of an engine.
    func testAnAccountChangeClosesTheGateAndForgetsTheState() async throws {
        let bound = CKRecord.ID(recordName: "synthetic-account"), another = CKRecord.ID(recordName: "another-account")
        let changes: [SyncEngineEvent.AccountChange] = [
            .signIn(another), .signIn(CKRecord.ID(recordName: CKCurrentUserDefaultName)), .switchAccounts(another), .switchAccounts(bound), .signOut,
        ]
        for change in changes {
            for closedBefore in [false, true] {
                let mac = makeMac(), message = "\(change) \(closedBefore)"
                cloudKit.onFetch = { engine in
                    if closedBefore { mac.access.setAvailable(false) }
                    engine.deliver(.accountChange(change), Self.state("1"), .didFetch)
                    XCTAssertFalse(mac.isGateOpen, message)
                }
                let failure = try await mac.fetch()
                XCTAssertEqual(failure, closedBefore ? .stalePermit : .accountUnavailable, message)
                XCTAssertEqual(mac.sink.log, [], message)
                XCTAssertNil(cloudKit.engine, message)
                mac.access.setAvailable(true)
                cloudKit.onFetch = { $0.deliver(Self.zoneRead, .didFetch) }
                _ = try await mac.fetch()
                XCTAssertEqual(cloudKit.engineStates.last, .some(nil), message)
            }
        }
    }

    private struct Operation {
        let name: String
        let call: @Sendable (Mac, SyncPermit) async throws -> Void
        /// Reports the error for one item, or for the operation.
        let report: (CKDatabaseOperation, CKError) -> Void
        /// Completes the operation.
        let finish: (CKDatabaseOperation) -> Void
    }

    private static let operations = [
        Operation(name: "a record in a scan", call: { _ = try await $0.transport.scanZone(zone: $1.libraryID, permit: $1.accountPermit, sink: $0.sink) },
                  report: { ($0 as? CKFetchRecordZoneChangesOperation)?.recordWasChangedBlock?(SyncSample.id(.tip), .failure($1)) },
                  finish: { ($0 as? CKFetchRecordZoneChangesOperation)?.fetchRecordZoneChangesResultBlock?(.failure(CKError(.networkFailure))) }),
        Operation(name: "a record read by name", call: { _ = try await $0.transport.fetchRecords(named: [.tip], zone: $1.libraryID, permit: $1) },
                  report: { ($0 as? CKFetchRecordsOperation)?.perRecordResultBlock?(SyncSample.id(.tip), .failure($1)) },
                  finish: { ($0 as? CKFetchRecordsOperation)?.fetchRecordsResultBlock?(.failure(CKError(.networkFailure))) }),
        Operation(name: "a record saved", call: { mac, permit in
            let batch = SyncOutboundBatch.statement(SyncSample.outbound(SyncSample.statement), tip: SyncSample.outbound(.tip))
            guard case .failed(let error) = await mac.transport.send(batch, permit: permit)[SyncSample.statement] else { return }
            throw error
        }, report: { ($0 as? CKModifyRecordsOperation)?.perRecordSaveBlock?(SyncSample.id(.tip), .failure($1)) },
                  finish: { ($0 as? CKModifyRecordsOperation)?.modifyRecordsResultBlock?(.failure(CKError(.networkFailure))) }),
        Operation(name: "an operation", call: { _ = try await $0.transport.libraryZones(permit: $1.accountPermit) },
                  report: { ($0 as? CKFetchRecordZonesOperation)?.fetchRecordZonesResultBlock?(.failure($1)) }, finish: { _ in }),
    ]

    /// Starts the call and returns its operation, which has reported nothing yet.
    private func start(_ operation: Operation, _ mac: Mac) async throws -> (CKDatabaseOperation, Task<SyncTransportError?, Never>) {
        let (arrived, arrival) = AsyncStream<CKDatabaseOperation>.makeStream(), permit = try mac.permit()
        cloudKit.onOperation = { arrival.yield($0) }
        let running = Task { () -> SyncTransportError? in
            do { try await operation.call(mac, permit) } catch { return error as? SyncTransportError }
            return nil
        }
        var operations = arrived.makeAsyncIterator()
        let next = await operations.next()
        return (try XCTUnwrap(next), running)
    }

    /// As the coordinator does.
    private func cancelWhenTheGateCloses(_ mac: Mac) {
        mac.access.onSyncTrafficStop(for: mac) { [weak mac] in mac?.transport.cancelAll() }
    }

    /// The gate cancels under its own lock, which every call that it cancels takes too.
    func testAGateThatClosesCancelsWhatRuns() async throws {
        for operation in Self.operations {
            let mac = makeMac()
            cancelWhenTheGateCloses(mac)
            let (running, ended) = try await start(operation, mac)
            mac.access.invalidateAccount()
            while !running.isCancelled { await Task.yield() }
            operation.report(running, CKError(.operationCancelled))
            operation.finish(running)
            let reason = await ended.value
            XCTAssertEqual(reason, .cancelled, operation.name)
        }
        let mac = mac, batch = SyncOutboundBatch.records(from: [SyncSample.outbound(items[0])])
        cancelWhenTheGateCloses(mac)
        for sends in [false, true] {
            let (started, start) = AsyncStream<Void>.makeStream()
            let cancels = cloudKit.cancelCount
            let run: @Sendable (Engine) async throws -> Void = { [cloudKit] _ in
                start.finish()
                // Its task counts as cancelled a moment before the engine is told.
                while cloudKit.cancelCount == cancels { await Task.yield() }
            }
            if sends { cloudKit.onSend = run } else { cloudKit.onFetch = run }
            mac.access.setAvailable(true)
            let ended = Task { sends ? try await mac.send(batch) == [self.items[0]: .failed(.cancelled)] : try await mac.fetch() == .cancelled }
            for await _ in started {}
            mac.access.invalidateAccount()
            let isCancelled = try await ended.value
            XCTAssertTrue(isCancelled, "sends: \(sends)")
        }
        XCTAssertEqual(cloudKit.cancelCount, 2)
        XCTAssertNil(cloudKit.engine)
    }

    func testAnAuthenticationFailureClosesTheGateBeforeItsOperationEnds() async throws {
        for operation in Self.operations {
            let mac = makeMac(), rechecks = Box<Int>()
            rechecks.value = 0
            cancelWhenTheGateCloses(mac)
            mac.access.onAuthenticationFailure { _ in rechecks.value! += 1 }
            let (running, ended) = try await start(operation, mac)
            XCTAssertTrue(mac.isGateOpen, operation.name)
            operation.report(running, denied)
            XCTAssertFalse(mac.isGateOpen, operation.name)
            operation.finish(running)
            let failure = await ended.value
            XCTAssertEqual(failure, .accountUnavailable, "\(operation.name): not the error it ended with, nor the permit")
            XCTAssertEqual(rechecks.value, 1, operation.name)
        }
    }

    func testALateAuthenticationFailureClosesOnlyTheEpochItCameFrom() async throws {
        for operation in Self.operations {
            let mac = makeMac()
            let (stale, first) = try await start(operation, mac)
            mac.access.setAvailable(false)
            mac.access.setAvailable(true)
            operation.report(stale, denied)
            XCTAssertTrue(mac.isGateOpen, operation.name)
            operation.finish(stale)
            let outlived = await first.value
            XCTAssertNotNil(outlived, operation.name)

            let (stopped, second) = try await start(operation, mac)
            mac.transport.cancelAll()
            while !stopped.isCancelled { await Task.yield() }
            operation.report(stopped, denied)
            XCTAssertFalse(mac.isGateOpen, "\(operation.name): the call is over, its epoch is not")
            operation.finish(stopped)
            let cancelled = await second.value
            XCTAssertEqual(cancelled, .cancelled, operation.name)
        }
    }

    /// Each of them behind another error, which would be the reason otherwise.
    func testAnAuthenticationFailureOfTheEngineClosesTheGateAsItArrives() async throws {
        let mac = mac, items = items, denied = denied, saved = SyncSample.record(items[0])
        let batch = SyncOutboundBatch.records(from: items.prefix(3).map { SyncSample.outbound($0) })
        let conflict = CKError(.serverRecordChanged, record: SyncSample.record(items[1], body: nil))
        cancelWhenTheGateCloses(mac)
        cloudKit.onSend = { engine in
            engine.deliver(.sent(saves: [(saved.recordID, .success(saved)), (SyncSample.id(items[1]), .failure(conflict)), (SyncSample.id(items[2]), .failure(denied))],
                                 deletions: []))
            XCTAssertFalse(mac.isGateOpen)
            throw CKError(.networkFailure)
        }
        let sent = try await mac.send(batch)
        XCTAssertEqual(sent, [items[0]: .saved(systemFields: SyncRecordMapping.systemFields(of: saved)),
                              items[1]: .failed(.accountUnavailable), items[2]: .failed(.accountUnavailable)], "what the event said is kept")

        mac.access.setAvailable(true)
        cloudKit.onOperation = { Self.answerRead($0) { _ in .failure(CKError(.unknownItem)) } }
        cloudKit.onSend = { engine in
            engine.deliver(.sent(saves: [(SyncSample.id(items[1]), .failure(conflict))], deletions: []))
            throw CKError(.partialFailure, items: ["one": denied, "two": CKError(.networkFailure)])
        }
        let refused = try await mac.send(batch)
        XCTAssertEqual(refused, outcomes(Array(items.prefix(3)), .failed(.accountUnavailable)))
        XCTAssertFalse(mac.isGateOpen)
        XCTAssertTrue(cloudKit.operations.isEmpty, "the conflict was not read first")

        mac.access.setAvailable(true)
        cloudKit.onSend = { $0.deliver(.sent(saves: [], deletions: [(SyncSample.id(SyncSample.envelope), .failure(denied))])) }
        let kept = try await mac.send(.deletions(from: [SyncDigest(rawValue: Data(repeating: 9, count: 32))!]))
        XCTAssertEqual(kept, [SyncSample.envelope: .failed(.accountUnavailable)])
        XCTAssertFalse(mac.isGateOpen)

        mac.access.setAvailable(true)
        cloudKit.onFetch = { engine in
            engine.deliver(.zoneFetched(SyncSample.zone, denied))
            XCTAssertFalse(mac.isGateOpen)
            throw CKError(.changeTokenExpired)
        }
        let fetched = try await mac.fetch()
        XCTAssertEqual(fetched, .accountUnavailable)

        mac.access.setAvailable(true)
        cloudKit.onFetch = {
            $0.deliver(.zoneFetched(SyncSample.zone, CKError(.changeTokenExpired)))
            throw denied
        }
        let expired = try await mac.fetch()
        XCTAssertEqual(expired, .accountUnavailable)
        XCTAssertFalse(mac.isGateOpen)
        XCTAssertEqual(mac.sink.log, [])
    }
}
