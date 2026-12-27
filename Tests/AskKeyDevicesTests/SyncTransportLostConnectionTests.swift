@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// What goes again when the connection to CloudKit was lost (credential-sync spec → Transport seam → A lost connection).
final class SyncTransportLostConnectionTests: SyncTransportCloudKitTestCase {
    private typealias Call = (name: String, body: (Mac) async throws -> Void)

    /// As CloudKit reports the first request on a connection that a router has dropped.
    private static let lost = failure(NSURLErrorNetworkConnectionLost)
    private static let offline = failure(NSURLErrorNotConnectedToInternet)

    private static func failure(_ code: Int) -> CKError {
        CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue,
                                  userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: code)]))
    }

    private var repeatable: [Call] {
        let items = items, library = SyncSample.library
        return [
            ("fetch", { _ = try await $0.transport.fetch(zone: library, permit: $0.permit(), sink: $0.sink) }),
            ("read by name", { _ = try await $0.transport.fetchRecords(named: items, zone: library, permit: $0.permit()) }),
            ("missing", { _ = try await $0.transport.missingRecords(named: items, zone: library, permit: $0.permit()) }),
            ("scan", { _ = try await $0.transport.scanZone(zone: library, permit: $0.permit().accountPermit, sink: $0.sink) }),
            ("create", { try await $0.transport.createZone(library, permit: $0.permit()) }),
            ("delete", { try await $0.transport.deleteZone(library, permit: $0.permit()) }),
            ("list", { _ = try await $0.transport.libraryZones(permit: $0.permit().accountPermit) }),
        ]
    }

    /// Fails the first calls with `errors`, answers every later one, and returns how many there were.
    private func calls(failing errors: [CKError], _ body: (Mac) async throws -> Void) async -> (count: Int, error: SyncTransportError?) {
        let count = Box<Int>()
        count.value = 0
        let next: @Sendable () -> CKError? = {
            count.value! += 1
            return count.value! <= errors.count ? errors[count.value! - 1] : nil
        }
        cloudKit.onFetch = { engine in
            if let error = next() { throw error }
            engine.deliver(Self.state("1"), .didFetch)
        }
        cloudKit.onSend = { _ in if let error = next() { throw error } }
        cloudKit.onOperation = { operation in
            if Self.answerSubscription(operation, .success(SyncSubscription.make())) { return }
            let result: Result<Void, any Error> = next().map { .failure($0) } ?? .success(())
            switch operation {
            case let operation as CKFetchRecordsOperation:
                if case .success = result { return Self.answerRead(operation) { _ in .failure(CKError(.unknownItem)) } }
                operation.fetchRecordsResultBlock?(result)
            case let operation as CKFetchRecordZoneChangesOperation:
                if case .success = result {
                    operation.recordZoneFetchResultBlock?(SyncSample.zone, .success((serverChangeToken: .synthetic(), clientChangeTokenData: nil, moreComing: false)))
                }
                operation.fetchRecordZoneChangesResultBlock?(result)
            case let operation as CKFetchRecordZonesOperation: operation.fetchRecordZonesResultBlock?(result)
            case let operation as CKModifyRecordZonesOperation:
                if case .success = result {
                    for zone in operation.recordZonesToSave ?? [] { operation.perRecordZoneSaveBlock?(zone.zoneID, .success(zone)) }
                    for id in operation.recordZoneIDsToDelete ?? [] { operation.perRecordZoneDeleteBlock?(id, .success(())) }
                }
                operation.modifyRecordZonesResultBlock?(result)
            case let operation as CKModifyRecordsOperation: operation.modifyRecordsResultBlock?(result)
            default: XCTFail("\(operation)")
            }
        }
        do {
            try await body(makeMac())
            return (count.value!, nil)
        } catch { return (count.value!, error as? SyncTransportError ?? .other) }
    }

    func testWhatChangesNothingTwiceGoesAgainAtOnceAndOnce() async {
        for (name, body) in repeatable {
            let once = await calls(failing: [Self.lost], body)
            XCTAssertEqual(once.count, 2, name)
            XCTAssertNil(once.error, name)
            let twice = await calls(failing: [Self.lost, Self.lost], body)
            XCTAssertEqual(twice.count, 2, name)
            XCTAssertEqual(twice.error, .networkUnavailable, name)
            let offline = await calls(failing: [Self.offline], body)
            XCTAssertEqual(offline.count, 1, name)
            XCTAssertEqual(offline.error, .networkUnavailable, name)
        }
    }

    /// Its answer may be what was lost, so CloudKit may have saved the records already.
    func testASendIsNotRepeated() async {
        let items = items
        let batches: [(String, SyncOutboundBatch)] = [
            ("on the engine", .records(from: [SyncSample.outbound(items[0])])),
            ("without one", .statement(SyncSample.outbound(SyncSample.statement), tip: SyncSample.outbound(.tip), recoveryEnvelope: nil)),
        ]
        for (name, batch) in batches {
            let sent = await calls(failing: [Self.lost]) { mac in
                let outcomes = try await mac.send(batch)
                XCTAssertTrue(outcomes.values.allSatisfy { $0 == .failed(.networkUnavailable) }, "\(name): \(outcomes)")
            }
            XCTAssertEqual(sent.count, 1, name)
        }
    }

    func testNothingIsRepeatedAfterACancelOrAClosedGate() async throws {
        let ends: [(SyncTransportError, @Sendable (Mac) -> Void)] = [
            (.cancelled, { $0.transport.cancelAll() }), (.stalePermit, { $0.access.setAvailable(false) }),
        ]
        for (expected, end) in ends {
            let mac = makeMac(), count = Box<Int>()
            count.value = 0
            cloudKit.onFetch = { _ in
                count.value! += 1
                end(mac)
                throw Self.lost
            }
            let failure = try await mac.fetch()
            XCTAssertEqual(failure, expected)
            XCTAssertEqual(count.value, 1, "\(expected)")
        }
    }
}
