@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// What every `SyncTransport` promises (credential-sync spec → Transport seam), on the in-memory
/// one: two Macs, A and B, on one server. Bodies are synthetic; nothing here opens them.
final class SyncTransportContractTests: XCTestCase {
    private final class Mac: SyncInboundSink, @unchecked Sendable {
        let access = DeviceUpgradeAccess(enabled: true)
        let transport: InMemorySyncTransport
        private(set) var pages: [SyncInboundPage] = []
        var state: Data?
        var onStage: () throws -> Void = {}

        init(_ server: InMemorySyncServer, _ device: String, state: Data? = nil, clock: ManualAwakeClock = ManualAwakeClock()) {
            transport = InMemorySyncTransport(server: server, device: device, state: state, clock: clock)
            self.state = state
        }

        var names: [String] { pages.flatMap(\.records).map(\.name) }
        var deletions: [String] { pages.flatMap(\.deletions) }

        func permit(_ library: SyncID = library, account: String = "synthetic-account") throws -> SyncPermit {
            SyncPermit(try access.permit(), libraryID: library, userRecordName: account)
        }

        func reopenGate() {
            access.setAvailable(false)
            access.setAvailable(true)
        }

        func stage(_ page: SyncInboundPage) throws {
            try onStage()
            pages.append(page)
        }

        func saveTransportState(_ state: Data) throws { self.state = state }

        /// What this fetch staged, or why it was incomplete.
        func fetch(limit: Duration = SyncTransportDeadline.standard) async throws -> [String] {
            pages = []
            try await transport.fetch(zone: library, permit: permit(), limit: limit, sink: self)
            return names
        }

        func send(_ batch: SyncOutboundBatch) async throws -> [SyncRecordName: SyncSendOutcome] {
            await transport.send(batch, permit: try permit())
        }

        /// Saves one record that must go through, and returns its system fields.
        @discardableResult
        func save(_ name: SyncRecordName, _ body: String, over systemFields: Data? = nil) async throws -> Data {
            let outcome = try await send(.records(from: [record(name, body, over: systemFields)]))[name]
            guard case .saved(let fields) = outcome else {
                XCTFail("not saved: \(String(describing: outcome))")
                return Data()
            }
            return fields
        }
    }

    private static let library = SyncID(rawValue: Data(repeating: 7, count: 16))!
    private let items = (1...4).map { SyncRecordName.item(SyncID(rawValue: Data(repeating: $0, count: 16))!) }
    private let statement = SyncRecordName.statement(SyncDigest(rawValue: Data(repeating: 8, count: 32))!)
    private let server = InMemorySyncServer()
    private let clock = ManualAwakeClock()
    private lazy var a = Mac(server, "A")
    private lazy var b = Mac(server, "B", clock: clock)

    override func setUp() {
        server.createZone(Self.library)
        // A call that never returns must fail the run, not hang it.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(60))
            fatalError("a call is still running")
        }
        addTeardownBlock { watchdog.cancel() }
    }

    private static func record(_ name: SyncRecordName, _ body: String, over systemFields: Data? = nil) -> SyncOutboundRecord {
        SyncOutboundRecord(name: name, epoch: name.recordType == .member ? 0 : 1, body: Data(body.utf8), systemFields: systemFields)
    }

    private func body(_ name: SyncRecordName) -> String? {
        server.records(in: Self.library).first { $0.name == name.text }?.body.map { String(decoding: $0, as: UTF8.self) }
    }

    private func append(over tip: Data?) -> SyncOutboundBatch {
        .statement(Self.record(statement, "statement"), tip: Self.record(.tip, "names it", over: tip))
    }

    private func assertThrows<T>(_ expected: SyncTransportError, file: StaticString = #filePath, line: UInt = #line,
                                 _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SyncTransportError, expected, file: file, line: line)
        }
    }

    // MARK: Fetching

    func testAFetchPagesChangesAndResumesFromTheCommittedState() async throws {
        for name in items { try await a.save(name, "1") }
        b.transport.pageSize = 3
        let all = try await b.fetch()
        XCTAssertEqual(all, items.map(\.text))
        XCTAssertEqual(b.pages.map(\.records.count), [3, 1])
        XCTAssertEqual(b.pages[0].records[0].recordName, items[0])
        let restarted = Mac(server, "B", state: b.state)
        let again = try await restarted.fetch()
        XCTAssertEqual(again, [])
        XCTAssertEqual(restarted.pages, [], "a fetch with no changes is complete without a page")
        server.deleteRecord(named: items[1].text, in: Self.library)
        _ = try await restarted.fetch()
        XCTAssertEqual(restarted.deletions, [items[1].text])
    }

    func testAnInterruptedFetchKeepsItsPagesAndTheNextOneGoesOn() async throws {
        for name in items { try await a.save(name, "1") }
        b.transport.pageSize = 2
        b.transport.failNext(.fetch, with: .timedOut, after: 1)
        await assertThrows(.timedOut) { try await b.fetch() }
        XCTAssertEqual(b.names, items.prefix(2).map(\.text))
        // One that fails before its first page never waits there.
        b.transport.failNext(.fetch, with: .networkUnavailable)
        let hold = b.transport.holdNext(.fetch)
        await assertThrows(.networkUnavailable) { try await b.fetch() }
        await hold.reached()
        let rest = try await b.fetch()
        XCTAssertEqual(rest, items.suffix(2).map(\.text))
    }

    func testAnExpiredTokenReadsTheWholeZoneAgain() async throws {
        for name in items { try await a.save(name, "1") }
        _ = try await b.fetch()
        server.deleteRecord(named: items[0].text, in: Self.library)
        server.expireChangeTokens(in: Self.library)
        b.transport.pageSize = 2
        b.transport.failNext(.fetch, with: .networkUnavailable, after: 1)
        await assertThrows(.networkUnavailable) { try await b.fetch() }
        XCTAssertEqual(b.names, [items[1].text, items[2].text])
        let rest = try await b.fetch()
        XCTAssertEqual(rest, [items[3].text])
        XCTAssertEqual(b.deletions, [], "the deletion before the restart is not reported")
    }

    func testAWithheldRecordIsHiddenFromOneMacWhoseFetchLooksComplete() async throws {
        try await a.save(items[2], "1")
        _ = try await b.fetch()
        server.deleteRecord(named: items[2].text, in: Self.library)
        _ = try await b.fetch()
        XCTAssertEqual(b.deletions, [items[2].text])
        try await a.save(items[0], "1")
        try await a.save(items[1], "1")
        let withheld = items[0].text, visible = items[1].text
        server.withhold(from: "B") { $0 != visible }
        let hidden = try await b.fetch()
        XCTAssertEqual(hidden, [items[1].text])
        let named = try await b.transport.fetchRecords(named: items, zone: Self.library, permit: b.permit())
        XCTAssertEqual(Array(named.keys), [items[1]])
        let other = try await Mac(server, "C").fetch()
        XCTAssertEqual(other, [items[0].text, items[1].text])
        server.release(to: "B")
        let late = try await b.fetch()
        XCTAssertEqual(late, [withheld])
        XCTAssertEqual(b.deletions, [], "a change it already had does not come again")
    }

    func testAScanReadsTheWholeZoneWithoutATransportState() async throws {
        for name in items { try await a.save(name, "1") }
        _ = try await b.fetch()
        let state = b.state
        b.transport.pageSize = 3
        let scan = Mac(server, "scan")
        try await b.transport.scanZone(zone: Self.library, permit: b.permit().accountPermit, sink: scan)
        XCTAssertEqual(scan.pages.map(\.records.count), [3, 1])
        XCTAssertNil(scan.state)
        XCTAssertEqual(b.state, state)
        let next = try await b.fetch()
        XCTAssertEqual(next, [], "a scan does not move the fetch's position")
    }

    func testAScanIsIncompleteWhenOneRecordOrPageFailed() async throws {
        for name in items { try await a.save(name, "1") }
        b.transport.pageSize = 2
        let account = try b.permit().accountPermit
        b.transport.unreadableRecords = [items[0].text: .networkUnavailable]
        let holed = Mac(server, "scan")
        await assertThrows(.networkUnavailable) { try await b.transport.scanZone(zone: Self.library, permit: account, sink: holed) }
        XCTAssertEqual(holed.names, items.dropFirst().map(\.text), "the page itself succeeded, and the scan went on")
        await assertThrows(.networkUnavailable) { try await b.transport.fetchRecords(named: items, zone: Self.library, permit: b.permit()) }
        b.transport.unreadableRecords = [:]
        b.transport.failNext(.scanZone, with: .rateLimited(retryAfter: 30), after: 1)
        let cut = Mac(server, "scan")
        await assertThrows(.rateLimited(retryAfter: 30)) { try await b.transport.scanZone(zone: Self.library, permit: account, sink: cut) }
        XCTAssertEqual(cut.names, items.prefix(2).map(\.text))
    }

    func testARecordKeepsANameThatIsNotItsOwn() {
        var fetched = SyncFetchedRecord(type: .item, name: items[0].text, formatVersion: 1, epoch: 1, body: Data(), systemFields: Data())
        XCTAssertEqual(fetched.recordName, items[0])
        fetched.type = .head
        XCTAssertNil(fetched.recordName)
        fetched = SyncFetchedRecord(type: .item, name: items[0].text.uppercased(), formatVersion: 1, epoch: 1, body: nil, systemFields: Data())
        XCTAssertNil(fetched.recordName)
    }

    // MARK: Sending

    func testASaveNeedsTheServersChangeTag() async throws {
        let first = try await a.save(items[0], "1")
        let second = try await a.save(items[0], "2", over: first)
        XCTAssertNotEqual(first, second)
        let current = try XCTUnwrap(server.records(in: Self.library).first)
        XCTAssertEqual(current.systemFields, second)
        for stale in [first, nil] {
            let outcomes = try await b.send(.records(from: [Self.record(items[0], "3", over: stale), Self.record(items[1], "3")]))
            XCTAssertEqual(outcomes[items[0]], .changedOnServer(current))
            guard case .saved = outcomes[items[1]] else { return XCTFail("records are refused on their own") }
            server.deleteRecord(named: items[1].text, in: Self.library)
        }
        server.ignoresChangeTags = true
        try await b.save(items[0], "3", over: first)
        XCTAssertEqual(body(items[0]), "3")
        // Replaying the old version gives it a change tag of its own.
        server.insert(current, in: Self.library)
        XCTAssertEqual(body(items[0]), "2")
        XCTAssertNotEqual(server.records(in: Self.library).first?.systemFields, current.systemFields)
    }

    func testARecordThatIsGoneIsSavedAgainAsANewOne() async throws {
        let first = try await a.save(items[0], "1")
        server.deleteRecord(named: items[0].text, in: Self.library)
        let missing = try await a.send(.records(from: [Self.record(items[0], "2", over: first)]))
        XCTAssertEqual(missing, [items[0]: .failed(.recordMissing)])
        try await a.save(items[0], "2")
        XCTAssertEqual(body(items[0]), "2")
    }

    func testALoneStatementIsRepairedWithoutItsTip() async throws {
        let batch = SyncOutboundBatch.records(from: [Self.record(statement, "statement")])
        XCTAssertFalse(batch.atomic)
        guard case .saved = try await a.send(batch)[statement] else { return XCTFail("a repair needs no tip") }
    }

    func testABatchCannotBeBuiltOverItsBounds() {
        let names = (0..<201).map { SyncRecordName.item(SyncID(rawValue: Data(repeating: 0, count: 15) + [UInt8($0)])!) }
        let small = names.map { Self.record($0, "1") }
        XCTAssertEqual(SyncOutboundBatch.records(from: small).saves, Array(small.prefix(200)))
        XCTAssertEqual(SyncOutboundBatch.records(from: small.suffix(1)).saves, small.suffix(1))
        func sized(_ counts: Int...) -> [SyncOutboundRecord] {
            zip(names, counts).map { Self.record($0, String(repeating: "x", count: $1)) }
        }
        let asset = SyncSealing.assetThreshold + 1
        for (queue, taken) in [(sized(600_000, 400_000, 1), 2), (sized(600_000, 400_001), 1), (sized(1, asset, 1), 1), (sized(asset, 1), 1),
                               (sized(asset - 1, 1), 2), ([], 0)] {
            XCTAssertEqual(SyncOutboundBatch.records(from: queue).saves, Array(queue.prefix(taken)), "\(queue.map(\.body.count))")
        }
        let twice = [small[0], small[1], small[0], small[2]]
        XCTAssertEqual(SyncOutboundBatch.records(from: twice).saves, Array(small.prefix(2)), "each name once")
        let digests = (0..<201).map { SyncDigest(rawValue: Data(repeating: 0, count: 31) + [UInt8($0)])! }
        XCTAssertEqual(SyncOutboundBatch.deletions(from: digests).deletions, digests.prefix(200).map(SyncRecordName.recoveryEnvelope))
        XCTAssertEqual(SyncOutboundBatch.deletions(from: [digests[0], digests[0]]).deletions, [.recoveryEnvelope(digests[0])])
    }

    func testAnAtomicBatchIsSavedWholeOrNotAtAll() async throws {
        let first = try await a.save(.tip, "found")
        let moved = try await b.save(.tip, "other", over: first)
        let refused = try await a.send(append(over: first))
        guard case .changedOnServer(let tip) = refused[.tip] else { return XCTFail("a moved tip must say so") }
        XCTAssertEqual(tip.systemFields, moved)
        XCTAssertEqual(refused[statement], .failed(.other))
        XCTAssertNil(body(statement))
        XCTAssertEqual(body(.tip), "other")
        a.transport.failNext(.send, with: .tooLarge)
        let tooLarge = try await a.send(append(over: moved))
        XCTAssertEqual(tooLarge, [.tip: .failed(.tooLarge), statement: .failed(.tooLarge)])
        XCTAssertNil(body(statement))
        // Only the reply is lost: the batch is there, whole, and the next try finds its own tip.
        a.transport.failNext(.send, with: .timedOut, after: 1)
        let lost = try await a.send(append(over: moved))
        XCTAssertEqual(lost, [.tip: .failed(.timedOut), statement: .failed(.timedOut)])
        XCTAssertEqual(body(statement), "statement")
        guard case .changedOnServer(let own) = try await a.send(append(over: moved))[.tip] else { return XCTFail("the tip moved") }
        XCTAssertEqual(own.body, Data("names it".utf8))
    }

    func testAConflictCarriesTheWholeServerRecordOrFails() async throws {
        let large = String(repeating: "x", count: SyncSealing.assetThreshold + 1)
        let current = try await a.save(items[0], large)
        let batch = SyncOutboundBatch.records(from: [Self.record(items[0], "small", over: Data("stale".utf8))])
        guard case .changedOnServer(let record) = try await b.send(batch)[items[0]] else { return XCTFail("expected a conflict") }
        XCTAssertEqual(record.body, Data(large.utf8))
        XCTAssertEqual(record.systemFields, current)
        // The read goes by the name that was sent, whatever type the server's record claims.
        var mistyped = record
        mistyped.type = .head
        server.insert(mistyped, in: Self.library)
        b.transport.unreadableRecords = [items[0].text: .networkUnavailable]
        let unread = try await b.send(batch)
        XCTAssertEqual(unread, [items[0]: .failed(.networkUnavailable)])
        b.transport.unreadableRecords = [:]
        server.withhold(from: "B")
        let withheld = try await b.send(batch)
        XCTAssertEqual(withheld, [items[0]: .failed(.recordMissing)], "the read by name does not find it")
        XCTAssertEqual(body(items[0]), large)
    }

    func testATimedOutSendKeepsWhatWasReported() async throws {
        a.transport.failNext(.send, with: .timedOut, after: 2, reporting: 1)
        let batch = SyncOutboundBatch.records(from: items.prefix(3).map { Self.record($0, "1") })
        let outcomes = try await a.send(batch)
        XCTAssertEqual(outcomes.count, 3)
        let reported = try XCTUnwrap(server.records(in: Self.library).first)
        XCTAssertEqual(outcomes[items[0]], .saved(systemFields: reported.systemFields))
        XCTAssertEqual(outcomes[items[1]], .failed(.timedOut))
        XCTAssertEqual(outcomes[items[2]], .failed(.timedOut))
        XCTAssertEqual(server.records(in: Self.library).map(\.name), items.prefix(2).map(\.text), "the second reached the server")
    }

    func testOnlyRecoveryEnvelopesAreDeleted() async throws {
        let digests = [1, 2].map { SyncDigest(rawValue: Data(repeating: $0, count: 32))! }
        let old = SyncRecordName.recoveryEnvelope(digests[0])
        try await a.save(old, "envelope")
        _ = try await b.fetch()
        let outcomes = try await a.send(.deletions(from: digests))
        XCTAssertEqual(outcomes, [old: .deleted, .recoveryEnvelope(digests[1]): .deleted])
        _ = try await b.fetch()
        XCTAssertEqual(b.deletions, [old.text])
    }

    // MARK: Permits and cancelling

    func testAPermitHoldsForOneAccountAndLibrary() async throws {
        let other = SyncID(rawValue: Data(repeating: 9, count: 16))!
        server.createZone(other)
        for permit in [try a.permit(other), try a.permit(account: "another-account")] {
            await assertThrows(.stalePermit) { try await a.transport.fetch(zone: Self.library, permit: permit, sink: a) }
            await assertThrows(.stalePermit) { try await a.transport.deleteZone(Self.library, permit: permit) }
        }
        let outcomes = await a.transport.send(append(over: nil), permit: try a.permit(account: "another-account"))
        XCTAssertEqual(outcomes, [.tip: .failed(.stalePermit), statement: .failed(.stalePermit)])
        XCTAssertEqual(server.records(in: Self.library), [])
        XCTAssertNil(a.state)
        // The body's own error is not mistaken for a stale permit.
        await assertThrows(.quotaExceeded) { try a.permit().checked { throw SyncTransportError.quotaExceeded } }
    }

    func testNothingHappensAfterTheGateClosed() async throws {
        for hasZone in [false, true] {
            if hasZone { try await a.save(items[0], "1") } else { server.deleteZone(Self.library) }
            let page = b.transport.holdNext(.fetch)
            let fetched = Task { [b] in try await b.fetch() }
            await page.reached()
            // The gate opens again at once, on the same account: only the generation differs.
            b.reopenGate()
            await page.release()
            await assertThrows(.stalePermit) { try await fetched.value }
            server.createZone(Self.library)
        }
        XCTAssertEqual(b.pages, [])
        XCTAssertNil(b.state)
        for (point, saved) in [(InMemorySyncTransport.Hold.Point.request, nil), (.reply, "1")] {
            let hold = b.transport.holdNext(.send, at: point)
            let sent = Task { [b, items] in try await b.send(.records(from: [Self.record(items[1], "1")])) }
            await hold.reached()
            b.reopenGate()
            await hold.release()
            let outcomes = try await sent.value
            XCTAssertEqual(outcomes, [items[1]: .failed(.stalePermit)])
            XCTAssertEqual(body(items[1]), saved)
        }
    }

    func testEverySinkCallChecksThePermit() async throws {
        try await a.save(items[0], "1")
        b.onStage = { [b] in b.access.setAvailable(false) }
        await assertThrows(.stalePermit) { try await b.fetch() }
        XCTAssertEqual(b.names, [items[0].text])
        XCTAssertNil(b.state, "the state came after the gate closed")
    }

    func testACancelledCallEndsAsCancelled() async throws {
        for byTask in [false, true] {
            let reply = a.transport.holdNext(.send)
            let name = items[byTask ? 1 : 0]
            let call = Task { [a] in try await a.send(.records(from: [Self.record(name, "1")])) }
            await reply.reached()
            if byTask { call.cancel() } else { a.transport.cancelAll() }
            let outcomes = try await call.value
            XCTAssertEqual(outcomes, [name: .failed(.cancelled)])
            XCTAssertEqual(body(name), "1", "a cancelled send may have reached the server")
        }
        _ = try await a.fetch()
        XCTAssertEqual(a.names.count, 2, "cancelling ends only the calls that were running")
        let zones = a.transport.holdNext(.libraryZones)
        let listed = Task { [a] in try await a.transport.libraryZones(permit: a.permit().accountPermit) }
        await zones.reached()
        a.transport.cancelAll()
        await assertThrows(.cancelled) { try await listed.value }
    }

    // MARK: Deadlines

    func testAFetchOrScanGetsTheTimeItsCallerGives() async throws {
        try await a.save(items[0], "1")
        for call in [InMemorySyncTransport.Call.fetch, .scanZone] {
            for limit in [600, 1200] {
                let page = b.transport.holdNext(call)
                let reading = Task { [b] in
                    if call == .fetch { return try await b.fetch(limit: .seconds(limit)) }
                    let scan = Mac(server, "scan")
                    try await b.transport.scanZone(zone: Self.library, permit: b.permit().accountPermit, limit: .seconds(limit), sink: scan)
                    return scan.names
                }
                await page.reached()
                clock.advance(by: .seconds(600))
                if limit == 600 {
                    await assertThrows(.timedOut) { try await reading.value }
                } else {
                    await page.release()
                    let names = try await reading.value
                    XCTAssertEqual(names, [items[0].text])
                }
            }
        }
    }

    func testNothingIsCommittedOnceACallEndedEarly() async throws {
        for name in items { try await a.save(name, "1") }
        let ends: [(SyncTransportError, (Mac, InMemorySyncTransport.Hold) async throws -> Void)] = [
            (.timedOut, { [clock] _, _ in clock.advance(by: .seconds(600)) }),
            (.cancelled, { mac, _ in mac.transport.cancelAll() }),
            (.stalePermit, { mac, page in
                mac.reopenGate()
                await page.release()
            }),
            (.other, { mac, page in
                mac.onStage = { throw CocoaError(.fileWriteOutOfSpace) }
                await page.release()
            }),
        ]
        for (reason, end) in ends {
            let mac = Mac(server, "B", clock: clock)
            mac.transport.pageSize = 2
            mac.transport.failNext(.fetch, with: .networkUnavailable, after: 1)
            await assertThrows(.networkUnavailable) { try await mac.fetch() }
            let committed = try XCTUnwrap(mac.state)
            let page = mac.transport.holdNext(.fetch)
            let fetched = Task { try await mac.fetch() }
            await page.reached()
            mac.transport.reportEngineState()
            XCTAssertEqual(mac.state, committed, "the held page is not staged yet")
            try await end(mac, page)
            await assertThrows(reason) { try await fetched.value }
            mac.onStage = {}
            mac.transport.reportEngineState()
            XCTAssertEqual(mac.pages, [], "\(reason)")
            XCTAssertEqual(mac.state, committed, "\(reason): the engine's state covers a page that was dropped")
            let rest = try await mac.fetch()
            XCTAssertEqual(rest, items.suffix(2).map(\.text), "\(reason): the dropped page arrives again")
            let last = mac.state
            mac.state = nil
            mac.transport.reportEngineState()
            XCTAssertEqual(mac.state, last, "a state after a call that ended well is committed")
        }
    }

    func testAnInjectedTimeoutOrCancelRetiresTheEngineAsARealOneDoes() async throws {
        try await a.save(items[0], "1")
        for (error, commits) in [(SyncTransportError.timedOut, false), (.cancelled, false), (.stalePermit, false),
                                 (.networkUnavailable, true)] {
            for call in [InMemorySyncTransport.Call.fetch, .send] {
                let mac = Mac(server, "B")
                _ = try await mac.fetch()
                mac.transport.failNext(call, with: error, after: 1, reporting: 1)
                if call == .fetch {
                    await assertThrows(error) { try await mac.fetch() }
                } else {
                    let batch = SyncOutboundBatch.records(from: [Self.record(items[1], "1"), Self.record(items[2], "1")])
                    let outcomes = try await mac.send(batch)
                    XCTAssertNotEqual(outcomes[items[1]], .failed(error), "it was reported before the end")
                    XCTAssertEqual(outcomes[items[2]], .failed(error))
                }
                mac.state = nil
                mac.transport.reportEngineState()
                XCTAssertEqual(mac.state != nil, commits, "\(call) \(error)")
            }
        }
    }

    func testAStatementSentBeforeTheFirstFetchNeedsNoEngine() async throws {
        for (fetched, refused) in [(false, false), (false, true), (true, false)] {
            let mac = Mac(server, "founder", clock: clock)
            if fetched { _ = try await mac.fetch() }
            // A fetch that never started is not the first one.
            let stale = try mac.permit(account: "another-account")
            if refused { await assertThrows(.stalePermit) { try await mac.transport.fetch(zone: Self.library, permit: stale, sink: mac) } }
            let hold = mac.transport.holdNext(.send, at: .request, ignoringCancel: true)
            let sent = Task { try await mac.send(append(over: nil)) }
            try await giveUp(hold)
            let outcomes = try await sent.value
            XCTAssertEqual(outcomes, [.tip: .failed(.timedOut), statement: .failed(.timedOut)])
            if fetched {
                await assertThrows(.notResponding) { try await mac.transport.libraryZones(permit: mac.permit().accountPermit) }
            } else {
                _ = try await mac.transport.libraryZones(permit: mac.permit().accountPermit)
            }
            await hold.release()
        }
        XCTAssertEqual(server.records(in: Self.library), [])
    }

    func testACallerThatIsAlreadyCancelledReachesNoServer() async throws {
        for fetched in [false, true] {
            if fetched { _ = try await a.fetch() }
            let sent = Task { [a] in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await a.send(append(over: nil))
            }
            let outcomes = try await sent.value
            XCTAssertEqual(outcomes, [.tip: .failed(.cancelled), statement: .failed(.cancelled)])
        }
        XCTAssertEqual(server.records(in: Self.library), [])
    }

    func testATransportDoesNotKeepItsSinkAlive() async throws {
        try await a.save(items[0], "1")
        weak var gone: Mac?
        do {
            let mac = Mac(server, "B")
            gone = mac
            _ = try await mac.fetch()
        }
        XCTAssertNil(gone)
    }

    func testEveryCallIsRefusedWhileAnEngineCallHasNotReturned() async throws {
        try await a.save(items[0], "1")
        let page = b.transport.holdNext(.fetch, ignoringCancel: true)
        let fetched = Task { [b] in try await b.fetch() }
        try await giveUp(page)
        await assertThrows(.timedOut) { try await fetched.value }
        let permit = try b.permit()
        await assertThrows(.notResponding) { try await b.fetch() }
        await assertThrows(.notResponding) { try await b.transport.fetchRecords(named: items, zone: Self.library, permit: permit) }
        await assertThrows(.notResponding) { try await b.transport.libraryZones(permit: permit.accountPermit) }
        let refused = try await b.send(.records(from: [Self.record(items[1], "1")]))
        XCTAssertEqual(refused, [items[1]: .failed(.notResponding)])
        await page.release()
        b.transport.reportEngineState()
        XCTAssertTrue(try permit.checked { true })
        XCTAssertEqual(b.pages, [], "the permit still holds, but the attempt has ended")
        XCTAssertNil(b.state)
        let again = try await b.fetch()
        XCTAssertEqual(again, [items[0].text])
        // A send that was given up has no outcome but the timeout, although it was saved.
        let reply = b.transport.holdNext(.send, ignoringCancel: true)
        let sent = Task { [b, items] in try await b.send(.records(from: [Self.record(items[1], "1")])) }
        try await giveUp(reply)
        let outcomes = try await sent.value
        XCTAssertEqual(outcomes, [items[1]: .failed(.timedOut)])
        XCTAssertEqual(body(items[1]), "1")
        await reply.release()
    }

    /// The deadline cancels the held call, which ignores that until the grace is over.
    private func giveUp(_ hold: InMemorySyncTransport.Hold) async throws {
        await hold.reached()
        clock.advance(by: .seconds(600))
        await hold.cancelled()
        clock.advance(by: .seconds(10))
    }

    // MARK: Zones

    func testZonesAreCreatedListedAndLost() async throws {
        let other = SyncID(rawValue: Data(repeating: 9, count: 16))!
        try await a.transport.createZone(other, permit: a.permit(other))
        let account = try a.permit().accountPermit
        let both = try await a.transport.libraryZones(permit: account)
        XCTAssertEqual(both, [Self.library, other])
        try await a.save(items[0], "1")
        try await a.transport.createZone(Self.library, permit: a.permit())
        XCTAssertEqual(body(items[0]), "1", "creating an existing zone changes nothing")
        _ = try await b.fetch()
        for _ in 1...2 { try await a.transport.deleteZone(Self.library, permit: a.permit()) }
        let left = try await a.transport.libraryZones(permit: account)
        XCTAssertEqual(left, [other])
        await assertThrows(.zoneMissing) { try await b.fetch() }
        await assertThrows(.zoneMissing) { try await b.transport.scanZone(zone: Self.library, permit: account, sink: b) }
        await assertThrows(.zoneMissing) { try await b.transport.fetchRecords(named: items, zone: Self.library, permit: b.permit()) }
        let outcomes = try await b.send(append(over: nil))
        XCTAssertEqual(outcomes, [.tip: .failed(.zoneMissing), statement: .failed(.zoneMissing)])
    }
}
