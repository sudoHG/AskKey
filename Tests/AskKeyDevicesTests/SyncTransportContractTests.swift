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
        private(set) var state: Data?
        var onStage: () throws -> Void = {}

        init(_ server: InMemorySyncServer, _ device: String, state: Data? = nil) {
            transport = InMemorySyncTransport(server: server, device: device, state: state)
            self.state = state
        }

        var names: [String] { pages.flatMap(\.records).map(\.name) }
        var deletions: [String] { pages.flatMap(\.deletions) }

        func permit(_ library: SyncID = library, account: String = "synthetic-account") throws -> SyncPermit {
            SyncPermit(try access.permit(), libraryID: library, userRecordName: account)
        }

        func stage(_ page: SyncInboundPage) throws {
            try onStage()
            pages.append(page)
        }

        func saveTransportState(_ state: Data) throws { self.state = state }

        /// What this fetch staged, or why it was incomplete.
        func fetch() async throws -> [String] {
            pages = []
            try await transport.fetch(zone: library, permit: permit(), sink: self)
            return names
        }

        func send(_ batch: SyncOutboundBatch) async throws -> [SyncRecordName: SyncSendOutcome] {
            await transport.send(batch, permit: try permit())
        }

        /// Saves one record that must go through, and returns its system fields.
        @discardableResult
        func save(_ name: SyncRecordName, _ body: String, over systemFields: Data? = nil) async throws -> Data {
            let outcome = try await send(.records([record(name, body, over: systemFields)]))[name]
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
    private lazy var a = Mac(server, "A")
    private lazy var b = Mac(server, "B")

    override func setUp() { server.createZone(Self.library) }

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
        let rest = try await b.fetch()
        XCTAssertEqual(rest, items.suffix(2).map(\.text))
    }

    func testAPageTheSinkRefusesArrivesAgain() async throws {
        try await a.save(items[0], "1")
        b.onStage = { throw CocoaError(.fileWriteOutOfSpace) }
        await assertThrows(.other) { try await b.fetch() }
        XCTAssertNil(b.state)
        b.onStage = {}
        let again = try await b.fetch()
        XCTAssertEqual(again, [items[0].text])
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
        try await a.save(items[0], "1")
        try await a.save(items[1], "1")
        let withheld = items[0].text
        server.withhold(from: "B") { $0 == withheld }
        let hidden = try await b.fetch()
        XCTAssertEqual(hidden, [items[1].text])
        let named = try await b.transport.fetchRecords(named: items, zone: Self.library, permit: b.permit())
        XCTAssertEqual(Array(named.keys), [items[1]])
        let other = try await Mac(server, "C").fetch()
        XCTAssertEqual(other, [items[0].text, items[1].text])
        server.release(to: "B")
        let late = try await b.fetch()
        XCTAssertEqual(late, [withheld])
    }

    func testAScanReadsTheWholeZoneWithoutATransportState() async throws {
        for name in items { try await a.save(name, "1") }
        _ = try await b.fetch()
        let state = b.state
        b.transport.pageSize = 3
        for expected in [SyncTransportError.networkUnavailable, nil] {
            let scan = Mac(server, "scan")
            if let expected {
                b.transport.failNext(.scanZone, with: expected, after: 1)
                await assertThrows(expected) { try await b.transport.scanZone(zone: Self.library, permit: b.permit().accountPermit, sink: scan) }
            } else {
                try await b.transport.scanZone(zone: Self.library, permit: b.permit().accountPermit, sink: scan)
                XCTAssertEqual(scan.names, items.map(\.text))
            }
            XCTAssertNil(scan.state)
        }
        XCTAssertEqual(b.state, state)
        let next = try await b.fetch()
        XCTAssertEqual(next, [], "a scan does not move the fetch's position")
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
            let outcomes = try await b.send(.records([Self.record(items[0], "3", over: stale), Self.record(items[1], "3")]))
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

    func testATimedOutSendKeepsWhatWasReported() async throws {
        a.transport.failNext(.send, with: .timedOut, after: 2, reporting: 1)
        let batch = SyncOutboundBatch.records(items.prefix(3).map { Self.record($0, "1") })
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
        let outcomes = try await a.send(.deletion(ofRecoveryEnvelopes: digests))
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

    func testAReplyAfterTheGateClosedHasNoEffect() async throws {
        try await a.save(items[0], "1")
        let fetchReply = b.transport.holdNext(.fetch), sendReply = b.transport.holdNext(.send)
        let fetched = Task { [b] in try await b.fetch() }
        let sent = Task { [b, items] in try await b.send(.records([Self.record(items[1], "1")])) }
        await fetchReply.reached()
        await sendReply.reached()
        // The gate opens again at once, on the same account: only the generation differs.
        b.access.setAvailable(false)
        b.access.setAvailable(true)
        fetchReply.release()
        sendReply.release()
        await assertThrows(.stalePermit) { try await fetched.value }
        let outcomes = try await sent.value
        XCTAssertEqual(outcomes, [items[1]: .failed(.stalePermit)])
        XCTAssertEqual(body(items[1]), "1", "the server had saved it")
        XCTAssertEqual(b.pages, [])
        XCTAssertNil(b.state)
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
            let call = Task { [a] in try await a.send(.records([Self.record(name, "1")])) }
            await reply.reached()
            if byTask { call.cancel() } else { a.transport.cancelAll() }
            let outcomes = try await call.value
            XCTAssertEqual(outcomes, [name: .failed(.cancelled)])
            XCTAssertEqual(body(name), "1", "a cancelled send may have reached the server")
        }
        _ = try await a.fetch()
        XCTAssertEqual(a.names.count, 2, "cancelling ends only the calls that were running")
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

    // MARK: The complete-fetch rule

    /// T1 recorded these orders (#434, P16); `state` is a `stateUpdate`, `page` a
    /// `fetchedRecordZoneChanges` and `didZone` a `didFetchRecordZoneChanges`.
    func testTheRecordedEventOrdersGiveTheRecordedVerdicts() {
        let withChanges = "willFetch > state > dbChanges > state > willZone > state > page > state > didZone > didFetch"
        let orders: [(String, SyncTransportError?)] = [
            ("willFetch > state > state > didFetch", nil),
            (withChanges, nil),
            ("willFetch > state > dbChanges > zoneDeleted > state > state > didFetch", .zoneMissing),
            // The same orders with one thing wrong.
            (withChanges.replacingOccurrences(of: " > didZone", with: ""), .other),
            (withChanges.replacingOccurrences(of: "didZone", with: "didZone > page"), .other),
            (withChanges.replacingOccurrences(of: "didZone", with: "didZone > page > didZone"), nil),
            (withChanges.replacingOccurrences(of: "didZone", with: "didZone!"), .networkUnavailable),
            (withChanges.replacingOccurrences(of: "page", with: "page!"), .networkUnavailable),
            ("willFetch > state > state! > didFetch", .networkUnavailable),
        ]
        for (order, expected) in orders {
            var completion = SyncFetchCompletion()
            for event in order.components(separatedBy: " > ") {
                let error: SyncTransportError? = event.hasSuffix("!") ? .networkUnavailable : nil
                switch event.prefix(while: { $0 != "!" }) {
                case "state": completion.record(.transportState(error))
                case "page": completion.record(.page(error))
                case "didZone": completion.record(.zoneFetched(error))
                case "zoneDeleted": completion.record(.zoneDeleted)
                default: break
                }
            }
            XCTAssertEqual(completion.failure(callError: nil), expected, order)
            XCTAssertEqual(completion.failure(callError: .timedOut), .timedOut, order)
        }
    }
}
