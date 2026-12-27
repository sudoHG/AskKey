@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// `CKSyncEngineSyncTransport` on a scripted CloudKit: what its engine's delegate commits, when an
/// engine is replaced, and what goes out without one (credential-sync spec → Transport seam).
final class SyncTransportCloudKitTests: SyncTransportCloudKitTestCase {
    // MARK: Fetching

    /// The events of a new engine's first fetch, in the order CloudKit sent them in T1.
    func testAFirstFetchCommitsPagesBeforeTheStateThatCoversThem() async throws {
        mac = makeMac(state: nil)
        let items = items
        cloudKit.onFetch = {
            $0.deliver(Self.signedIn, Self.state("1"), .databaseChanges(modified: [SyncSample.otherZone, SyncSample.zone], deleted: [SyncSample.otherZone]),
                       .page(records: [CKRecord(recordType: "SyncItem", recordID: CKRecord.ID(recordName: "x", zoneID: SyncSample.otherZone))], deletions: []),
                       .zoneFetched(SyncSample.otherZone, CKError(.networkFailure)), Self.state("2"), Self.page(items[0], items[1]), Self.state("3"), .page(records: [], deletions: [SyncSample.id(items[2])]),
                       Self.state("4"), Self.zoneRead, .didFetch)
        }
        let failure = try await mac.fetch()
        XCTAssertNil(failure)
        // No state before the zone was read: a zone that is gone would then look like one without changes.
        XCTAssertEqual(mac.sink.log, [items[0].text, items[1].text, "state 3", "-" + items[2].text, "state 4"])
        XCTAssertEqual(cloudKit.engineStates, [nil])
        let options = try XCTUnwrap(cloudKit.fetchOptions)
        XCTAssertTrue(options.scope.contains(SyncSample.zone))
        XCTAssertFalse(options.scope.contains(SyncSample.otherZone))
        XCTAssertEqual(options.operationGroup.defaultConfiguration?.timeoutIntervalForRequest, 30)
        XCTAssertEqual(options.operationGroup.defaultConfiguration?.timeoutIntervalForResource, 600)
        XCTAssertEqual(options.operationGroup.defaultConfiguration?.qualityOfService, .userInitiated)

        cloudKit.onFetch = { $0.deliver(Self.state("5"), .didFetch) }
        let unchanged = try await mac.fetch()
        XCTAssertNil(unchanged, "a fetch without changes has no zone event")
        XCTAssertEqual(mac.sink.log.last, "state 5")
        XCTAssertEqual(cloudKit.engineStates.count, 1)
    }

    /// Each of them on an engine that starts from state 0, and what the next engine starts from.
    func testAnIncompleteFetchSaysWhyAndNeverMovesPastWhatItDropped() async throws {
        let items = items
        let unreadable = SyncSample.record(items[1], body: nil, asset: uploads.appendingPathComponent("gone"))
        let cases: [(String, SyncTransportError, isRetired: Bool, committed: String, @Sendable (Engine) throws -> Void)] = [
            ("asset without a file", .other, true, "0", { $0.deliver(.page(records: [unreadable], deletions: []), Self.state("1"), Self.zoneRead, .didFetch) }),
            ("second page", .other, true, "1", { $0.deliver(Self.page(items[0]), Self.state("1"), .page(records: [unreadable], deletions: []),
                                                            Self.state("2"), Self.zoneRead, .didFetch) }),
            ("state", .other, true, "0", { $0.deliver(.stateUpdate(.failure(CocoaError(.coderInvalidValue))), Self.state("1"), .didFetch) }),
            ("zone deleted", .zoneMissing, true, "0", { $0.deliver(.databaseChanges(modified: [], deleted: [SyncSample.zone]), Self.state("1"), .didFetch) }),
            ("zone made again", .zoneMissing, true, "0", { $0.deliver(.databaseChanges(modified: [SyncSample.zone], deleted: [SyncSample.zone]), Self.page(items[0]),
                                                                       Self.state("1"), Self.zoneRead, .didFetch) }),
            ("zone not found", .zoneMissing, true, "0", { $0.deliver(.zoneFetched(SyncSample.zone, CKError(.zoneNotFound)), Self.state("1"), .didFetch) }),
            ("zone error", .networkUnavailable, false, "1", { $0.deliver(Self.page(items[0]), Self.state("1"), .zoneFetched(SyncSample.zone, CKError(.networkFailure)), .didFetch) }),
            ("no zone result", .other, false, "1", { $0.deliver(Self.page(items[0]), Self.state("1"), .didFetch) }),
            ("call error", .rateLimited(retryAfter: nil), false, "1", { $0.deliver(Self.state("1"), .didFetch); throw CKError(.zoneBusy) }),
            ("short circuit", .other, false, "0", { _ in }),
        ]
        for (name, expected, isRetired, committed, deliver) in cases {
            mac = makeMac()
            cloudKit.onFetch = { try deliver($0) }
            let failure = try await mac.fetch()
            XCTAssertEqual(failure, expected, name)
            XCTAssertEqual(cloudKit.engine == nil, isRetired, name)
            XCTAssertEqual(mac.sink.log.last { $0.hasPrefix("state") } ?? "state 0", "state " + committed, name)
            mac.access.setAvailable(false)
            mac.access.setAvailable(true)
            cloudKit.onFetch = { $0.deliver(.didFetch) }
            _ = try await mac.fetch()
            XCTAssertEqual(cloudKit.engineStates.last, Data(committed.utf8), name)
        }
    }

    func testAFailedStageDropsEverythingAfterItInAndOutsideTheCall() async throws {
        let items = items
        mac.sink.onStage = { throw CocoaError(.fileWriteOutOfSpace) }
        let delegate = Box<SyncEngineDelegate>()
        cloudKit.onFetch = {
            delegate.value = $0.delegate
            $0.deliver(Self.page(items[0]), Self.state("1"), Self.zoneRead, .didFetch)
        }
        let failure = try await mac.fetch()
        XCTAssertEqual(failure, .other)
        mac.sink.onStage = {}
        delegate.value?.handle(Self.page(items[1]))
        delegate.value?.handle(Self.state("2"))
        XCTAssertEqual(mac.sink.log, [])
        cloudKit.onFetch = { $0.deliver(Self.page(items[0]), Self.state("1"), Self.zoneRead, .didFetch) }
        let again = try await mac.fetch()
        XCTAssertNil(again)
        XCTAssertEqual(mac.sink.log, [items[0].text, "state 1"])
        XCTAssertEqual(cloudKit.engineStates, [Data("0".utf8), Data("0".utf8)])
    }

    func testAStateBetweenCallsGoesToTheLastSinkWhileThePermitHolds() async throws {
        cloudKit.onSend = { $0.deliver(Self.state("1")) }
        _ = try await mac.send(.records(from: [SyncSample.outbound(items[0])]))
        XCTAssertEqual(mac.sink.log, ["state 1"], "an engine that a send built has the sink of the transport")
        let other = Sink()
        try await mac.transport.fetch(zone: SyncSample.library, permit: mac.permit(), sink: other)
        cloudKit.engine?.deliver(Self.state("2"))
        XCTAssertEqual(other.log, ["state 2"])
        mac.access.setAvailable(false)
        cloudKit.engine?.deliver(Self.state("3"))
        mac.access.setAvailable(true)
        cloudKit.engine?.deliver(Self.state("4"))
        XCTAssertEqual(other.log, ["state 2"])
        XCTAssertEqual(mac.sink.log, ["state 1"])
        _ = try await mac.fetch()
        XCTAssertEqual(cloudKit.engineStates.last, Data("2".utf8))
    }

    func testAStateForASinkThatIsGoneRetiresTheEngine() async throws {
        var sink: Sink? = Sink()
        weak var gone = sink
        try await mac.transport.fetch(zone: SyncSample.library, permit: mac.permit(), sink: XCTUnwrap(sink))
        sink = nil
        XCTAssertNil(gone)
        cloudKit.onSend = { $0.deliver(Self.state("1")) }
        _ = try await mac.send(.records(from: [SyncSample.outbound(items[0])]))
        XCTAssertNil(cloudKit.engine)
        XCTAssertEqual(mac.sink.log, [])
        _ = try await mac.fetch()
        XCTAssertEqual(cloudKit.engineStates, [Data("0".utf8), Data("0".utf8)])
    }

    /// The engine has one also for a zone it says nothing about.
    func testAnEmptyPageDoesNotSayThatTheZoneExists() async throws {
        let empty = SyncEngineEvent.page(records: [], deletions: [])
        mac = makeMac(state: nil)
        cloudKit.onFetch = { $0.deliver(empty, Self.state("1"), .zoneFetched(SyncSample.zone, CKError(.networkFailure)), Self.state("2"), .didFetch) }
        let failure = try await mac.fetch()
        XCTAssertEqual(failure, .networkUnavailable)
        XCTAssertEqual(mac.sink.log, [])
        cloudKit.onFetch = { $0.deliver(empty, Self.state("3"), Self.zoneRead, Self.state("4"), .didFetch) }
        let next = try await mac.fetch()
        XCTAssertNil(next)
        XCTAssertEqual(mac.sink.log, ["state 4"])

        mac = makeMac(state: nil)
        cloudKit.onFetch = { $0.deliver(empty, Self.state("5"), .didFetch) }
        cloudKit.onOperation = { Self.answerZones($0, []) }
        let missing = try await mac.fetch()
        XCTAssertEqual(missing, .zoneMissing)
        XCTAssertEqual(mac.sink.log, [])
    }

    /// CKSyncEngine lists the zones there are, and says nothing of one that is not.
    func testAZoneThatANewEngineNeverSawIsLookedFor() async throws {
        for (zones, expected) in [([SyncSample.otherZone], SyncTransportError.zoneMissing), ([SyncSample.zone], .other)] {
            mac = makeMac(state: nil)
            cloudKit.onFetch = { $0.deliver(Self.signedIn, Self.state("1"), .databaseChanges(modified: [SyncSample.otherZone], deleted: []), Self.state("2"), .didFetch) }
            cloudKit.onOperation = { Self.answerZones($0, zones) }
            let failure = try await mac.fetch()
            XCTAssertEqual(failure, expected)
            XCTAssertEqual(mac.sink.log, [])
            _ = try await mac.fetch()
            XCTAssertEqual(cloudKit.engineStates.suffix(2), [nil, nil], "the next engine starts over")
        }
    }

    func testAnExpiredTokenReadsTheWholeZoneWithinTheCall() async throws {
        let items = items
        let expired: [@Sendable (Engine) throws -> Void] = [
            { _ in throw CKError(.changeTokenExpired) },
            { $0.deliver(.zoneFetched(SyncSample.zone, CKError(.changeTokenExpired)), Self.state("1"), .didFetch) },
        ]
        for (count, expire) in expired.enumerated() {
            mac = makeMac()
            cloudKit.onFetch = { [cloudKit] in
                if cloudKit.engineStates.last != .some(nil) { return try expire($0) }
                $0.deliver(Self.page(items[0]), Self.state("2"), Self.zoneRead, .didFetch)
            }
            let failure = try await mac.fetch()
            XCTAssertNil(failure)
            XCTAssertEqual(mac.sink.log.suffix(2), [items[0].text, "state 2"])
            XCTAssertEqual(cloudKit.engineStates.count, 2 * (count + 1))
        }
        mac = makeMac()
        cloudKit.onFetch = { _ in throw CKError(.changeTokenExpired) }
        let failure = try await mac.fetch()
        XCTAssertEqual(failure, .other, "once in a call")
        XCTAssertEqual(cloudKit.engineStates.suffix(2), [Data("0".utf8), nil])
        XCTAssertEqual(cloudKit.engineStates.count, 2 * (expired.count + 1))
    }

    // MARK: Engines

    func testALibraryStartsWithoutTheStateOfAnother() async throws {
        let mac = mac, other = SyncID(rawValue: Data(repeating: 1, count: 16))!
        cloudKit.onFetch = { $0.deliver(Self.state("1"), .didFetch) }
        _ = try await mac.fetch()
        cloudKit.onOperation = { operation in
            if Self.answerSubscription(operation, .success(SyncSubscription.make())) { return }
            guard let operation = operation as? CKModifyRecordsOperation else { return Self.answerZones(operation, [SyncSample.zone]) }
            for record in operation.recordsToSave ?? [] {
                XCTAssertEqual(record.recordID.zoneID, CKRecordZone.ID(library: other))
                operation.perRecordSaveBlock?(record.recordID, .success(record))
            }
            operation.modifyRecordsResultBlock?(.success(()))
        }
        let batch = SyncOutboundBatch.statement(SyncSample.outbound(SyncSample.statement), tip: SyncSample.outbound(.tip))
        let sent = try await mac.send(batch, other)
        for name in [SyncRecordName.tip, SyncSample.statement] { guard case .saved = sent[name] else { return XCTFail("\(sent)") } }
        XCTAssertEqual(cloudKit.engineStates, [Data("0".utf8)], "its first statement goes out without an engine")

        let failure = try await mac.fetch(other)
        XCTAssertEqual(failure, .zoneMissing, "no engine has seen its zone")
        XCTAssertEqual(mac.sink.log, ["state 1"])
        _ = try await mac.fetch()
        XCTAssertEqual(cloudKit.engineStates, [Data("0".utf8), nil, Data("1".utf8)])
    }

    func testAStateThatNoEngineCanStartFromIsAsGoodAsNone() async throws {
        let items = items
        cloudKit.refusesState = { $0 != nil }
        cloudKit.onFetch = { $0.deliver(Self.page(items[0]), Self.state("1"), Self.zoneRead, .didFetch) }
        let failure = try await mac.fetch()
        XCTAssertNil(failure)
        XCTAssertEqual(cloudKit.engineStates, [nil])
    }

    func testAnEngineThatCannotBeBuiltLeavesTheSlotFree() async throws {
        cloudKit.refusesState = { _ in true }
        let failure = try await mac.fetch()
        XCTAssertEqual(failure, .other)
        cloudKit.refusesState = { _ in false }
        cloudKit.onFetch = { $0.deliver(.page(records: [], deletions: []), Self.state("1"), Self.zoneRead, .didFetch) }
        let next = try await mac.fetch()
        XCTAssertNil(next)
    }

    /// `FakeSyncCloudKit` fails the test if a second engine is built while the first one lives.
    func testTwoTransportsShareOneSlotButNotAnEngine() async throws {
        let mac = mac, other = makeMac(state: "9")
        // The same gate and account, as when a coordinator is replaced.
        func fetchOther() async throws {
            try await other.transport.fetch(zone: SyncSample.library, permit: mac.permit(), sink: other.sink)
        }
        _ = try await mac.fetch()
        cloudKit.onFetch = { $0.deliver(Self.state("10"), .didFetch) }
        try await fetchOther()
        XCTAssertEqual(cloudKit.engineStates, [Data("0".utf8), Data("9".utf8)])
        XCTAssertEqual(other.sink.log, ["state 10"])
        XCTAssertEqual(mac.sink.log, [])

        // One of them is stuck.
        let (held, release) = AsyncStream<Void>.makeStream(), (started, start) = AsyncStream<Void>.makeStream()
        cloudKit.onFetch = { _ in
            start.finish()
            await Task { for await _ in held {} }.value
        }
        let ended = Task { try await mac.fetch() }
        for await _ in started {}
        while !slot.isStuck {
            clock.advance(by: .seconds(600))
            await Task.yield()
        }
        let reason = try await ended.value
        XCTAssertEqual(reason, .timedOut)
        let built = cloudKit.engineStates.count
        let refused = await other.transport.send(.records(from: [SyncSample.outbound(items[0])]), permit: try mac.permit())
        XCTAssertEqual(refused, [items[0]: .failed(.notResponding)])
        do {
            _ = try await other.transport.libraryZones(permit: mac.permit().accountPermit)
            XCTFail("a plain operation started")
        } catch { XCTAssertEqual(error as? SyncTransportError, .notResponding) }
        XCTAssertEqual(cloudKit.engineStates.count, built)
        XCTAssertTrue(cloudKit.operations(CKFetchRecordZonesOperation.self).isEmpty)
        // Also for a transport that did not make the call.
        let returned = Task { [slot] in
            await other.transport.stuckCallReturned()
            return slot.isStuck
        }
        for _ in 0..<200 { await Task.yield() }
        release.finish()
        let isStuck = await returned.value
        XCTAssertFalse(isStuck)
        cloudKit.onFetch = { $0.deliver(.didFetch) }
        try await fetchOther()
        XCTAssertEqual(cloudKit.engineStates.count, built + 1)
    }

    func testTransportsUseTheSlotOfTheProcess() async throws {
        func make() -> CKSyncEngineSyncTransport {
            CKSyncEngineSyncTransport(cloudKit: cloudKit, state: nil, sink: mac.sink, uploads: uploads)
        }
        let first = make(), second = make(), sink = mac.sink, permit = try mac.permit()
        let (held, release) = AsyncStream<Void>.makeStream(), (started, start) = AsyncStream<Void>.makeStream()
        cloudKit.onFetch = { _ in
            start.finish()
            for await _ in held {}
        }
        let running = Task { try? await first.fetch(zone: SyncSample.library, permit: permit, sink: sink) }
        for await _ in started {}
        let sent = await second.send(.records(from: [SyncSample.outbound(items[0])]), permit: permit)
        XCTAssertEqual(sent, [items[0]: .failed(.notResponding)])
        release.finish()
        await running.value
    }

    func testACancelledCallCancelsItsEngineAndDropsWhatFollows() async throws {
        let items = items
        let other = makeMac()
        let started = AsyncStream<Void>.makeStream()
        cloudKit.onFetch = { engine in
            engine.deliver(Self.page(items[0]), Self.state("1"))
            started.continuation.finish()
            await Self.untilCancelled()
            engine.deliver(Self.page(items[1]), Self.state("2"), Self.zoneRead, .didFetch)
        }
        let mac = mac
        let ended = Task { try await mac.fetch() }
        for await _ in started.stream {}
        other.transport.cancelAll()
        XCTAssertEqual(cloudKit.cancelCount, 0, "another transport's calls")
        mac.transport.cancelAll()
        let reason = try await ended.value
        XCTAssertEqual(reason, .cancelled)
        XCTAssertEqual(cloudKit.cancelCount, 1)
        XCTAssertEqual(mac.sink.log, [items[0].text, "state 1"])
        XCTAssertNil(cloudKit.engine)
    }
}
