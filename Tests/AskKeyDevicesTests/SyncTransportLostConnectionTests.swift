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

    private static func partial(_ errors: [CKError]) -> CKError {
        let items = errors.enumerated().map { (AnyHashable(CKRecordZone.ID(zoneName: "synthetic-\($0.offset)")), $0.element as any Error) }
        return CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: Dictionary(uniqueKeysWithValues: items)])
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

    /// CloudKit may say it of the zone or of one record, or wrap it, while the call itself succeeds or fails in another way.
    func testItIsFoundWhereverCloudKitPutsIt() async throws {
        let items = items
        for (error, count, failure) in [(Self.lost, 2, nil), (Self.offline, 1, .networkUnavailable)] as [(CKError, Int, SyncTransportError?)] {
            let fetches: [(String, @Sendable (Engine) throws -> Void)] = [
                ("zone", { $0.deliver(.zoneFetched(SyncSample.zone, error), .didFetch) }), ("wrapped", { _ in throw Self.partial([error]) }),
            ]
            for (name, fail) in fetches {
                let tried = tries()
                cloudKit.onFetch = { engine in
                    guard tried() > 1 else { return try fail(engine) }
                    engine.deliver(Self.state("1"), .didFetch)
                }
                let result = try await makeMac().fetch()
                XCTAssertEqual(result, failure, name)
                XCTAssertEqual(tried() - 1, count, name)
            }
            let mac = makeMac(), tried = tries()
            cloudKit.onOperation = { operation in
                // The Macs above look for their subscription in the background.
                if Self.answerSubscription(operation, .success(SyncSubscription.make())) { return }
                let isFirst = tried() == 1
                Self.answerRead(operation) { .failure(isFirst && $0.recordName == items[1].text ? error : CKError(.unknownItem)) }
            }
            do {
                let read = try await mac.transport.fetchRecords(named: items, zone: SyncSample.library, permit: mac.permit())
                XCTAssertNil(failure)
                XCTAssertEqual(read, [:])
            } catch { XCTAssertEqual(error as? SyncTransportError, failure) }
            XCTAssertEqual(tried() - 1, count)
        }
        // Something else failed too, so this is no lost connection alone.
        let tried = tries()
        cloudKit.onFetch = { _ in
            _ = tried()
            throw Self.partial([Self.lost, CKError(.zoneBusy)])
        }
        let mixed = try await makeMac().fetch()
        XCTAssertNotNil(mixed)
        XCTAssertEqual(tried() - 1, 1)
    }

    /// Counts its calls.
    private func tries() -> @Sendable () -> Int {
        let count = Box<Int>()
        count.value = 0
        return {
            count.value! += 1
            return count.value!
        }
    }

    /// The page fails as a whole after some of it has arrived, or only one of its records does.
    func testAPageThatIsReadAgainIsStagedOnce() async throws {
        let items = items
        for isWhole in [true, false] {
            let mac = makeMac(), tried = tries(), before = cloudKit.operations.count
            cloudKit.onOperation = { operation in
                guard let operation = operation as? CKFetchRecordZoneChangesOperation else { return XCTFail("\(operation)") }
                let attempt = tried()
                func record(_ name: SyncRecordName, _ error: CKError? = nil) {
                    operation.recordWasChangedBlock?(SyncSample.id(name), error.map { .failure($0) } ?? .success(SyncSample.record(name)))
                }
                record(items[attempt == 1 ? 0 : 1])
                if attempt > 1 { operation.recordWithIDWasDeletedBlock?(SyncSample.id(.tip), "synthetic") }
                if attempt == 2, isWhole { return operation.fetchRecordZoneChangesResultBlock!(.failure(Self.lost)) }
                if attempt > 1 { record(items[2], attempt == 2 ? Self.lost : nil) }
                operation.recordZoneFetchResultBlock?(SyncSample.zone, .success((serverChangeToken: .synthetic(), clientChangeTokenData: nil,
                                                                                moreComing: attempt == 1)))
                operation.fetchRecordZoneChangesResultBlock?(.success(()))
            }
            let unread = try await mac.transport.scanZone(zone: SyncSample.library, permit: mac.permit().accountPermit, sink: mac.sink)
            XCTAssertEqual(unread, [])
            XCTAssertEqual(mac.sink.log, items.prefix(3).map(\.text) + ["-" + SyncRecordName.tip.text], "\(isWhole)")
            let pages = cloudKit.operations.dropFirst(before).compactMap { $0 as? CKFetchRecordZoneChangesOperation }
            XCTAssertEqual(pages.map { $0.configurationsByRecordZoneID?[SyncSample.zone]?.previousServerChangeToken != nil }, [false, true, true])
            XCTAssertEqual(Set(pages.map(ObjectIdentifier.init)).count, 3)
        }
    }

    /// The first try may have deleted it.
    func testAZoneThatTheFirstTryDeletedIsDeleted() async {
        let deleted = await calls(failing: [Self.lost, CKError(.zoneNotFound)]) { try await $0.transport.deleteZone(SyncSample.library, permit: $0.permit()) }
        XCTAssertEqual(deleted.count, 2)
        XCTAssertNil(deleted.error)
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

            // A plain operation reports the lost connection all the same.
            mac.access.setAvailable(true)
            cloudKit.onOperation = { operation in
                count.value! += 1
                end(mac)
                (operation as? CKFetchRecordZonesOperation)?.fetchRecordZonesResultBlock?(.failure(Self.lost))
            }
            do {
                _ = try await mac.transport.libraryZones(permit: mac.permit().accountPermit)
                XCTFail("\(expected)")
            } catch { XCTAssertEqual(error as? SyncTransportError, expected) }
            XCTAssertEqual(count.value, 2, "\(expected)")
        }
    }
}
