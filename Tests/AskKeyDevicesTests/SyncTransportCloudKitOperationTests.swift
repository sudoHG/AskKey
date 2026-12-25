@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// What `CKSyncEngineSyncTransport` sends and reads, through its engine and through plain
/// operations, on a scripted CloudKit.
final class SyncTransportCloudKitOperationTests: SyncTransportCloudKitTestCase {
    private func saved(_ record: CKRecord) -> SyncSendOutcome { .saved(systemFields: SyncRecordMapping.systemFields(of: record)) }

    private var statement: SyncOutboundBatch {
        .statement(SyncSample.outbound(SyncSample.statement), tip: SyncSample.outbound(.tip), recoveryEnvelope: SyncSample.outbound(SyncSample.envelope))
    }

    private func assertThrows<T>(_ expected: SyncTransportError, line: UInt = #line, _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", line: line)
        } catch { XCTAssertEqual(error as? SyncTransportError, expected, line: line) }
    }

    // MARK: Sending

    func testASendHandsItsBatchOverOnceAndReportsEachRecord() async throws {
        let names = items + [.head(SyncID(rawValue: Data(repeating: 6, count: 16))!)]
        let newer = SyncSample.record(names[1], body: Data("newer".utf8))
        let handed = Box<[CKSyncEngine.RecordZoneChangeBatch?]>(), wasUntracked = Box<Bool>()
        cloudKit.onSend = { [cloudKit] engine in
            wasUntracked.value = cloudKit.hasUntrackedChanges
            let batch = engine.delegate?.nextBatch()
            engine.deliver(.sent(saves: [
                (SyncSample.id(names[0]), .success(batch!.recordsToSave[0])),
                (SyncSample.id(names[1]), .failure(CKError(.serverRecordChanged, record: newer))),
                (SyncSample.id(names[2]), .failure(CKError(.unknownItem))),
                (SyncSample.id(names[3]), .failure(CKError(.zoneNotFound))),
            ], deletions: []))
            handed.value = [batch, engine.delegate?.nextBatch()]
            throw CKError(.partialFailure, items: ["a": CKError(.unknownItem), "b": CKError(.serverRecordChanged)])
        }
        let outcomes = try await mac.send(.records(from: names.map { SyncSample.outbound($0) }))
        let batch = try XCTUnwrap(handed.value?[0])
        XCTAssertEqual(batch.recordsToSave.map(\.recordID), names.map(SyncSample.id))
        XCTAssertFalse(batch.atomicByZone)
        XCTAssertNil(handed.value?[1], "each batch has a call of its own")
        XCTAssertEqual(wasUntracked.value, true)
        XCTAssertFalse(cloudKit.hasUntrackedChanges)
        XCTAssertEqual(outcomes, [
            names[0]: saved(batch.recordsToSave[0]), names[1]: .changedOnServer(try SyncRecordMapping.fetched(newer)),
            names[2]: .failed(.recordMissing), names[3]: .failed(.zoneMissing), names[4]: .failed(.other),
        ])
        let options = try XCTUnwrap(cloudKit.sendOptions)
        XCTAssertTrue(options.scope.contains(SyncSample.id(names[0])))
        XCTAssertEqual(options.operationGroup.defaultConfiguration?.timeoutIntervalForResource, 600)
        XCTAssertNil(cloudKit.engine?.delegate?.nextBatch(), "between calls")
    }

    func testDeletionsAreReportedToo() async throws {
        let digests = (1...3).map { SyncDigest(rawValue: Data(repeating: $0, count: 32))! }
        let names = digests.map(SyncRecordName.recoveryEnvelope)
        cloudKit.onSend = { engine in
            XCTAssertEqual(engine.delegate?.nextBatch()?.recordIDsToDelete, names.map(SyncSample.id))
            engine.deliver(.sent(saves: [], deletions: [
                (SyncSample.id(names[0]), .success(())), (SyncSample.id(names[1]), .failure(CKError(.unknownItem))),
                (SyncSample.id(names[2]), .failure(CKError(.networkFailure))),
            ]))
        }
        let outcomes = try await mac.send(.deletions(from: digests))
        XCTAssertEqual(outcomes, [names[0]: .deleted, names[1]: .deleted, names[2]: .failed(.networkUnavailable)])
    }

    func testNoBatchIsHandedOverOnceTheGateClosed() async throws {
        let mac = mac, handed = Box<Bool>()
        cloudKit.onSend = { engine in
            mac.access.setAvailable(false)
            handed.value = engine.delegate?.nextBatch() != nil
        }
        let sent = try await mac.send(.records(from: [SyncSample.outbound(items[0])]))
        XCTAssertEqual(sent, [items[0]: .failed(.stalePermit)])
        XCTAssertEqual(handed.value, false)
    }

    func testASendThatTimesOutKeepsWhatWasReportedBefore() async throws {
        let items = items, clock = clock
        cloudKit.onSend = { engine in
            let records = engine.delegate!.nextBatch()!.recordsToSave
            engine.deliver(.sent(saves: [(records[0].recordID, .success(records[0]))], deletions: []))
            clock.advance(by: .seconds(600))
            await Self.untilCancelled()
            engine.deliver(.sent(saves: [(records[1].recordID, .success(records[1]))], deletions: []), Self.state("1"))
        }
        let outcomes = try await mac.send(.records(from: items.prefix(2).map { SyncSample.outbound($0) }))
        guard case .saved = outcomes[items[0]] else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(outcomes[items[1]], .failed(.timedOut), "although CloudKit has it")
        XCTAssertEqual(mac.sink.log, [])
        XCTAssertEqual(cloudKit.cancelCount, 1)
    }

    /// CloudKit leaves the asset out of the record it refuses a save with.
    func testAConflictOverAnAssetIsReadByName() async throws {
        let items = items
        let url = uploads.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        try Data("large".utf8).write(to: url)
        cloudKit.onSend = { engine in
            let batch = engine.delegate!.nextBatch()!
            engine.deliver(.sent(saves: batch.recordsToSave.map {
                ($0.recordID, .failure(CKError(.serverRecordChanged, record: SyncSample.record(SyncRecordName(text: $0.recordID.recordName)!, body: nil))))
            }, deletions: []))
        }
        cloudKit.onOperation = {
            Self.answerRead($0) { id in
                switch id.recordName {
                case items[0].text: .success(SyncSample.record(items[0], body: nil, asset: url))
                case items[1].text: .failure(CKError(.unknownItem))
                default: .failure(CKError(.networkFailure))
                }
            }
        }
        let outcomes = try await mac.send(.records(from: items.prefix(3).map { SyncSample.outbound($0) }))
        guard case .changedOnServer(let record) = outcomes[items[0]] else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(record.body, Data("large".utf8))
        XCTAssertEqual(outcomes[items[1]], .failed(.recordMissing))
        XCTAssertEqual(outcomes[items[2]], .failed(.networkUnavailable))

        cloudKit.onOperation = { ($0 as? CKFetchRecordsOperation)?.fetchRecordsResultBlock?(.failure(CKError(.zoneBusy))) }
        let unread = try await mac.send(.records(from: [SyncSample.outbound(items[0])]))
        XCTAssertEqual(unread, [items[0]: .failed(.rateLimited(retryAfter: nil))])

        let tip = SyncSample.record(.tip)
        cloudKit.onOperation = { operation in
            guard let operation = operation as? CKModifyRecordsOperation else { return Self.answerRead(operation) { _ in .success(tip) } }
            operation.perRecordSaveBlock?(tip.recordID, .failure(CKError(.serverRecordChanged, record: SyncSample.record(.tip, body: nil))))
            operation.modifyRecordsResultBlock?(.success(()))
        }
        let plain = try await makeMac(state: nil).send(statement)
        XCTAssertEqual(plain[.tip], .changedOnServer(try SyncRecordMapping.fetched(tip)), "without an engine too")
    }

    /// Before the first fetch there is no engine, and after it the engine sends.
    func testAStatementGoesOutWholeWithAndWithoutAnEngine() async throws {
        let batch = statement, names: [SyncRecordName] = [.tip, SyncSample.statement, SyncSample.envelope]
        let newer = SyncSample.record(.tip, body: Data("newer".utf8))
        cloudKit.onOperation = { operation in
            if Self.answerSubscription(operation, .success(SyncSubscription.make())) { return }
            guard let operation = operation as? CKModifyRecordsOperation else { return XCTFail("\(operation)") }
            XCTAssertTrue(operation.isAtomic)
            XCTAssertNil(operation.recordIDsToDelete)
            XCTAssertEqual(operation.savePolicy, .ifServerRecordUnchanged)
            XCTAssertEqual(operation.recordsToSave?.map(\.recordID), names.map(SyncSample.id))
            XCTAssertEqual(operation.configuration?.timeoutIntervalForRequest, 30)
            XCTAssertEqual(operation.configuration?.timeoutIntervalForResource, 600)
            XCTAssertEqual(operation.qualityOfService, .userInitiated)
            for name in names {
                let error = name == .tip ? CKError(.serverRecordChanged, record: newer) : CKError(.batchRequestFailed)
                operation.perRecordSaveBlock?(SyncSample.id(name), .failure(error))
            }
            operation.modifyRecordsResultBlock?(.failure(CKError(.partialFailure)))
        }
        let refused: [SyncRecordName: SyncSendOutcome] = [
            .tip: .changedOnServer(try SyncRecordMapping.fetched(newer)), SyncSample.statement: .failed(.other), SyncSample.envelope: .failed(.other),
        ]
        let plain = try await mac.send(batch)
        XCTAssertEqual(plain, refused)
        XCTAssertEqual(cloudKit.engineStates.count, 0)
        XCTAssertEqual(cloudKit.operations(CKModifyRecordsOperation.self).count, 1)

        _ = try await mac.fetch()
        cloudKit.onSend = { engine in
            let handed = engine.delegate!.nextBatch()!
            XCTAssertTrue(handed.atomicByZone)
            XCTAssertEqual(handed.recordsToSave.map(\.recordID), names.map(SyncSample.id))
            engine.deliver(.sent(saves: handed.recordsToSave.map { ($0.recordID, .success($0)) }, deletions: []))
        }
        let sent = try await mac.send(batch)
        for name in names { guard case .saved = sent[name] else { return XCTFail("\(name)") } }
        XCTAssertEqual(cloudKit.operations(CKModifyRecordsOperation.self).count, 1)
        await settle(1)
    }

    func testAPlainSendKeepsEachOutcomeAsItArrived() async throws {
        let batch = statement, clock = clock, arrived = AsyncStream<CKModifyRecordsOperation>.makeStream()
        cloudKit.onOperation = { arrived.continuation.yield($0 as! CKModifyRecordsOperation) }
        var operations = arrived.stream.makeAsyncIterator()
        let ends: [(SyncTransportError, isStopped: Bool, (Mac) -> Void)] = [
            (.cancelled, true, { $0.transport.cancelAll() }), (.timedOut, true, { _ in clock.advance(by: .seconds(600)) }), (.networkUnavailable, false, { _ in }),
        ]
        for (expected, isStopped, end) in ends {
            let mac = makeMac(state: nil)
            let sending = Task { try await mac.send(batch) }
            let next = await operations.next()
            let operation = try XCTUnwrap(next), records = try XCTUnwrap(operation.recordsToSave)
            operation.perRecordSaveBlock?(records[0].recordID, .success(records[0]))
            end(mac)
            if isStopped {
                while !operation.isCancelled { await Task.yield() }
                operation.perRecordSaveBlock?(records[1].recordID, .success(records[1]))
            }
            operation.modifyRecordsResultBlock?(.failure(CKError(.networkFailure)))
            let outcomes = try await sending.value
            XCTAssertEqual(outcomes, [.tip: saved(records[0]), SyncSample.statement: .failed(expected), SyncSample.envelope: .failed(expected)])
        }
    }

    /// The batch, with its files, is made inside the call. The cancel comes while a record is made.
    func testACancelReachesASendThatIsStillPreparing() async throws {
        let mac = mac, sending = Box<Task<[SyncRecordName: SyncSendOutcome], any Error>>()
        defer { RecordIDStandIn.onDecode = {} }
        let fields = SyncSample.systemFieldsThatCallBack
        for batch in [SyncOutboundBatch.records(from: [SyncSample.outbound(items[0], count: 900_001, over: fields(items[0]))]),
                      .statement(SyncSample.outbound(SyncSample.statement), tip: SyncSample.outbound(.tip, over: fields(.tip)))] {
            for cancel in [{ mac.transport.cancelAll() }, { sending.value?.cancel() }] {
                let decoded = Box<Bool>(), (ready, start) = AsyncStream<Void>.makeStream()
                RecordIDStandIn.onDecode = {
                    decoded.value = true
                    cancel()
                }
                sending.value = Task {
                    for await _ in ready {}
                    return try await mac.send(batch)
                }
                start.finish()
                let outcomes = try await sending.value?.value
                XCTAssertEqual(outcomes, self.outcomes(batch.saves.map(\.name), .failed(.cancelled)))
                XCTAssertEqual(decoded.value, true)
            }
        }
        XCTAssertEqual(cloudKit.engineStates.count, 0)
        XCTAssertEqual(cloudKit.operations.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: uploads.path), [])
    }

    func testABodyOverTheThresholdGoesIntoAPrivateFileForAsLongAsTheSend() async throws {
        let items = items, file = Box<URL>()
        for (count, usesAsset) in [(900_000, false), (900_001, true)] {
            cloudKit.onSend = { engine in
                let record = engine.delegate!.nextBatch()!.recordsToSave[0]
                XCTAssertEqual((record["body"] as? Data)?.count, usesAsset ? nil : count)
                file.value = (record["bodyAsset"] as? CKAsset)?.fileURL
                guard let url = file.value else { return }
                XCTAssertEqual(try Data(contentsOf: url), Data(repeating: 5, count: count))
                func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
                XCTAssertEqual(try mode(url), 0o600)
                XCTAssertEqual(try mode(url.deletingLastPathComponent()), 0o700)
                throw CKError(.networkFailure)
            }
            let outcomes = try await mac.send(.records(from: [SyncSample.outbound(items[0], count: count)]))
            XCTAssertEqual(outcomes, [items[0]: .failed(usesAsset ? .networkUnavailable : .other)])
            XCTAssertEqual(file.value != nil, usesAsset)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: uploads.path), [])
    }

    // MARK: Plain operations

    private typealias Answer = (name: SyncRecordName, result: Result<CKRecord, any Error>)

    private func scan(_ pages: [([Answer], moreComing: Bool)]) async throws -> Result<[SyncUnreadRecord], SyncTransportError> {
        let next = Box<Int>()
        next.value = 0
        cloudKit.onOperation = { operation in
            guard let operation = operation as? CKFetchRecordZoneChangesOperation else { return XCTFail("\(operation)") }
            let (records, moreComing) = pages[next.value!]
            XCTAssertFalse(operation.fetchAllChanges)
            XCTAssertEqual(operation.configurationsByRecordZoneID?[SyncSample.zone]?.previousServerChangeToken != nil, next.value! > 0)
            next.value! += 1
            for record in records { operation.recordWasChangedBlock?(SyncSample.id(record.name), record.result) }
            operation.recordZoneFetchResultBlock?(SyncSample.zone, .success((serverChangeToken: .synthetic(), clientChangeTokenData: nil, moreComing: moreComing)))
            operation.fetchRecordZoneChangesResultBlock?(.success(()))
        }
        do {
            return .success(try await mac.transport.scanZone(zone: SyncSample.library, permit: mac.permit().accountPermit, limit: .seconds(1200),
                                                             sink: mac.sink))
        } catch { return .failure(error as? SyncTransportError ?? .other) }
    }

    func testAScanReadsEveryPageInAnOperationOfItsOwn() async throws {
        let records = items.map { Answer($0, .success(SyncSample.record($0))) }
        let whole = try await scan([(Array(records[..<2]), true), ([], true), (Array(records[2...]), false)])
        XCTAssertEqual(whole, .success([]))
        XCTAssertEqual(mac.sink.log, items.map(\.text))
        XCTAssertEqual(cloudKit.operations.count, 3)
        XCTAssertEqual(cloudKit.operations.last?.configuration?.timeoutIntervalForResource, 1200)
        XCTAssertEqual(cloudKit.engineStates.count, 0)

        mac = makeMac()
        let partial = try await scan([([records[0], (.tip, .failure(CKError(.quotaExceeded)))], true),
                                      ([(items[2], .failure(CKError(.networkFailure))), records[1]], false)])
        XCTAssertEqual(partial, .success([.init(name: SyncRecordName.tip.text, error: .quotaExceeded),
                                          .init(name: items[2].text, error: .networkUnavailable)]), "each by its own name and error")
        XCTAssertEqual(mac.sink.log, items.prefix(2).map(\.text), "the others are staged")

        mac.sink.onStage = { throw CocoaError(.fileWriteOutOfSpace) }
        let unstaged = try await scan([([records[0]], true), ([records[1]], false)])
        XCTAssertEqual(unstaged, .failure(.other))
        XCTAssertEqual(cloudKit.operations.count, 6)

        cloudKit.onOperation = { ($0 as? CKFetchRecordZoneChangesOperation)?.fetchRecordZoneChangesResultBlock?(.failure(CKError(.zoneNotFound))) }
        await assertThrows(.zoneMissing) {
            try await self.mac.transport.scanZone(zone: SyncSample.library, permit: self.mac.permit().accountPermit, sink: self.mac.sink)
        }
    }

    /// The page it staged stays, so only the caller can start over.
    func testAScanWhoseTokenExpiresFails() async throws {
        let mac = mac, first = SyncSample.record(items[0])
        cloudKit.onOperation = { operation in
            guard let operation = operation as? CKFetchRecordZoneChangesOperation else { return XCTFail("\(operation)") }
            if operation.configurationsByRecordZoneID?[SyncSample.zone]?.previousServerChangeToken == nil {
                operation.recordWasChangedBlock?(first.recordID, .success(first))
                operation.recordZoneFetchResultBlock?(SyncSample.zone, .success((serverChangeToken: .synthetic(), clientChangeTokenData: nil, moreComing: true)))
            } else {
                operation.recordZoneFetchResultBlock?(SyncSample.zone, .failure(CKError(.changeTokenExpired)))
            }
            operation.fetchRecordZoneChangesResultBlock?(.success(()))
        }
        await assertThrows(.other) {
            try await mac.transport.scanZone(zone: SyncSample.library, permit: mac.permit().accountPermit, sink: mac.sink)
        }
        XCTAssertEqual(cloudKit.operations.count, 2)
        XCTAssertEqual(mac.sink.log, [items[0].text])
    }

    func testAPlainOperationThatIsCancelledOrOutlivesItsPermitHasNoEffect() async throws {
        let mac = mac, arrived = AsyncStream<CKFetchRecordZoneChangesOperation>.makeStream()
        cloudKit.onOperation = { arrived.continuation.yield($0 as! CKFetchRecordZoneChangesOperation) }
        func answer(_ operation: CKFetchRecordZoneChangesOperation) {
            operation.recordWasChangedBlock?(SyncSample.id(.tip), .success(SyncSample.record(.tip)))
            operation.recordZoneFetchResultBlock?(SyncSample.zone, .success((serverChangeToken: .synthetic(), clientChangeTokenData: nil, moreComing: false)))
            operation.fetchRecordZoneChangesResultBlock?(.success(()))
        }
        var operations = arrived.stream.makeAsyncIterator()
        for (expected, end) in [(SyncTransportError.cancelled, { mac.transport.cancelAll() }),
                                (.stalePermit, { mac.access.setAvailable(false); mac.access.setAvailable(true) })] as [(SyncTransportError, () -> Void)] {
            let permit = try mac.permit().accountPermit
            let scan = Task { try await mac.transport.scanZone(zone: SyncSample.library, permit: permit, sink: mac.sink) }
            let next = await operations.next()
            let operation = try XCTUnwrap(next)
            end()
            if expected == .cancelled { while !operation.isCancelled { await Task.yield() } }
            answer(operation)
            await assertThrows(expected) { try await scan.value }
        }
        XCTAssertEqual(mac.sink.log, [])
        mac.access.setAvailable(false)
        let sent = cloudKit.operations.count, stale = SyncAccountPermit(try DeviceUpgradeAccess(enabled: true).permit(), userRecordName: "another-account")
        await assertThrows(.stalePermit) { try await mac.transport.libraryZones(permit: stale) }
        XCTAssertEqual(cloudKit.operations.count, sent)
    }

    /// The permit is checked where the operation is submitted, not only when its call begins.
    func testAnOperationIsSubmittedOnlyUnderItsAttempt() async throws {
        let permit = try mac.permit().accountPermit, attempt = SyncTransportAttempt(permit)
        let operation = CKFetchRecordsOperation(recordIDs: [SyncSample.id(.tip)])
        cloudKit.onOperation = { Self.answerRead($0) { _ in .success(SyncSample.record(.tip)) } }
        mac.access.setAvailable(false)
        await assertThrows(.stalePermit) {
            try await self.cloudKit.results(of: operation, under: attempt, permit) { item, done in
                operation.perRecordResultBlock = item
                operation.fetchRecordsResultBlock = done
            } as [CKRecord.ID: Result<CKRecord, any Error>]
        }
        XCTAssertTrue(cloudKit.operations.isEmpty)
    }

    func testRecordsAreReadByNameInBatches() async throws {
        let names = (0..<401).map { SyncRecordName.item(SyncID(rawValue: Data(repeating: 0, count: 14) + Data([UInt8($0 / 256), UInt8($0 % 256)]))!) }
        cloudKit.onOperation = {
            Self.answerRead($0) { id in
                id == SyncSample.id(names[400]) ? .failure(CKError(.unknownItem)) : .success(SyncSample.record(SyncRecordName(text: id.recordName)!))
            }
        }
        let found = try await mac.transport.fetchRecords(named: names + [names[0]], zone: SyncSample.library, permit: mac.permit())
        XCTAssertEqual(Set(found.keys), Set(names.dropLast()))
        XCTAssertEqual(found[names[7]]?.name, names[7].text)
        XCTAssertEqual(cloudKit.operations(CKFetchRecordsOperation.self).map { $0.recordIDs?.count }, [200, 200, 1])

        cloudKit.onOperation = { Self.answerRead($0) { _ in .failure(CKError(.networkFailure)) } }
        await assertThrows(.networkUnavailable) { try await self.mac.transport.fetchRecords(named: [.tip], zone: SyncSample.library, permit: self.mac.permit()) }
        cloudKit.onOperation = { ($0 as? CKFetchRecordsOperation)?.fetchRecordsResultBlock?(.success(())) }
        await assertThrows(.other) { try await self.mac.transport.fetchRecords(named: [.tip], zone: SyncSample.library, permit: self.mac.permit()) }
        await assertThrows(.stalePermit) {
            try await self.mac.transport.fetchRecords(named: [.tip], zone: SyncID(rawValue: Data(repeating: 1, count: 16))!, permit: self.mac.permit())
        }
    }

    /// It asks for no field, and only CloudKit's word that there is no record counts.
    func testMissingRecordsAreAskedForWithoutTheirFields() async throws {
        cloudKit.onOperation = {
            Self.answerRead($0) { id in
                switch id.recordName {
                case SyncRecordName.tip.text: .success(SyncSample.record(.tip))
                case SyncSample.statement.text: .failure(CKError(.unknownItem))
                default: .failure(CKError(.networkFailure))
                }
            }
        }
        let names = [SyncRecordName.tip, SyncSample.statement, SyncSample.items[0]]
        let missing = try await mac.transport.missingRecords(named: names, zone: SyncSample.library, permit: mac.permit())
        XCTAssertEqual(missing, [SyncSample.statement])
        XCTAssertEqual(cloudKit.operations(CKFetchRecordsOperation.self).map(\.desiredKeys), [[]])
        cloudKit.onOperation = { ($0 as? CKFetchRecordsOperation)?.fetchRecordsResultBlock?(.failure(CKError(.networkFailure))) }
        await assertThrows(.networkUnavailable) {
            try await self.mac.transport.missingRecords(named: [.tip], zone: SyncSample.library, permit: self.mac.permit())
        }
    }

    func testZones() async throws {
        let transport = mac.transport, permit = try mac.permit()
        let deletion = Box<any Error>()
        cloudKit.onOperation = { operation in
            guard let operation = operation as? CKModifyRecordZonesOperation else {
                return Self.answerZones(operation, [SyncSample.otherZone, SyncSample.zone, CKRecordZone.ID(zoneName: "library_NOT", ownerName: CKCurrentUserDefaultName)])
            }
            for zone in operation.recordZonesToSave ?? [] { operation.perRecordZoneSaveBlock?(zone.zoneID, .success(zone)) }
            for id in operation.recordZoneIDsToDelete ?? [] {
                operation.perRecordZoneDeleteBlock?(id, deletion.value.map { .failure($0) } ?? .success(()))
            }
            operation.modifyRecordZonesResultBlock?(.success(()))
        }
        try await transport.createZone(SyncSample.library, permit: permit)
        XCTAssertEqual(cloudKit.operations(CKModifyRecordZonesOperation.self).first?.recordZonesToSave?.map(\.zoneID), [SyncSample.zone])
        let zones = try await transport.libraryZones(permit: permit.accountPermit)
        XCTAssertEqual(zones, [SyncSample.library])
        try await transport.deleteZone(SyncSample.library, permit: permit)
        deletion.value = CKError(.zoneNotFound)
        try await transport.deleteZone(SyncSample.library, permit: permit)
        deletion.value = CKError(.networkFailure)
        await assertThrows(.networkUnavailable) { try await transport.deleteZone(SyncSample.library, permit: permit) }
    }

    // MARK: Subscription

    /// The check follows a complete fetch without holding it up, so a test waits for it.
    private func settle(_ looks: Int) async {
        while cloudKit.answeredCount(CKFetchSubscriptionsOperation.self) < looks { await Task.yield() }
        // Time for one too many.
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(cloudKit.operations(CKFetchSubscriptionsOperation.self).count, looks)
    }

    func testAMissingSubscriptionIsSavedAfterTheFirstCompleteFetchOfAnEngine() async throws {
        cloudKit.onFetch = { _ in }
        _ = try await mac.fetch()
        await settle(0)

        cloudKit.onFetch = { $0.deliver(.didFetch) }
        cloudKit.onOperation = { Self.answerSubscription($0, .failure(CKError(.networkFailure))) }
        _ = try await mac.fetch()
        await settle(1)
        XCTAssertEqual(cloudKit.operations.count, 1, "no answer is not an answer that there is none")

        cloudKit.onOperation = { operation in
            if Self.answerSubscription(operation, .failure(CKError(.unknownItem))) { return }
            guard let operation = operation as? CKModifySubscriptionsOperation else { return XCTFail("\(operation)") }
            let subscription = operation.subscriptionsToSave![0]
            operation.perSubscriptionSaveBlock?(subscription.subscriptionID, .success(subscription))
            operation.modifySubscriptionsResultBlock?(.success(()))
        }
        // The next complete fetch after the failure is known.
        while cloudKit.operations(CKModifySubscriptionsOperation.self).isEmpty { _ = try await mac.fetch() }
        await settle(2)
        let saves = cloudKit.operations(CKModifySubscriptionsOperation.self)
        XCTAssertEqual(saves.count, 1)
        let subscription = try XCTUnwrap(saves.first?.subscriptionsToSave?.first as? CKDatabaseSubscription)
        XCTAssertEqual(subscription.subscriptionID, "askkey_sync")
        XCTAssertEqual(subscription.notificationInfo?.shouldSendContentAvailable, true)
        XCTAssertNil(subscription.notificationInfo?.alertBody)
        XCTAssertNil(subscription.notificationInfo?.soundName)

        _ = try await mac.fetch()
        await settle(2)
        mac = makeMac()
        cloudKit.onOperation = { Self.answerSubscription($0, .success(CKDatabaseSubscription(subscriptionID: "askkey_sync"))) }
        _ = try await mac.fetch()
        await settle(3)
        XCTAssertEqual(cloudKit.operations(CKModifySubscriptionsOperation.self).count, 1, "an existing one is left as it is")
    }
}
