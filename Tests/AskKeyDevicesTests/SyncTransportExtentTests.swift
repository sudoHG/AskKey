@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// What a fetch says it has read (credential-sync spec → Transport seam → Expired change tokens), on both transports.
/// Only a read of the whole zone lets a Mac look for records that are gone, so what has read less must never say so.
final class SyncTransportExtentTests: SyncTransportCloudKitTestCase {
    private final class Reader: SyncInboundSink, @unchecked Sendable {
        let access = DeviceUpgradeAccess(enabled: true)
        let transport: InMemorySyncTransport
        var state: Data?
        var onStage: () -> Void = {}

        init(_ server: InMemorySyncServer, _ device: String, state: Data? = nil) {
            transport = InMemorySyncTransport(server: server, device: device, state: state, clock: ManualAwakeClock())
        }

        func stage(_ page: SyncInboundPage) throws { onStage() }
        func saveTransportState(_ state: Data) throws { self.state = state }

        func permit() throws -> SyncPermit {
            SyncPermit(try access.permit(), libraryID: SyncSample.library, userRecordName: "synthetic-account")
        }

        /// Nil when the fetch was incomplete.
        func fetch() async throws -> SyncFetchExtent? {
            try? await transport.fetch(zone: SyncSample.library, permit: permit(), sink: self)
        }

        func save(_ names: SyncRecordName...) async throws {
            let records = names.map { SyncOutboundRecord(name: $0, epoch: 1, body: Data("synthetic".utf8), systemFields: nil) }
            _ = await transport.send(.records(from: records), permit: try permit())
        }
    }

    private func named(_ names: SyncRecordName...) -> SyncFetchExtent { .wholeZone(named: Set(names.map(\.text))) }

    /// The names of which the server has no record. Of one whose own answer failed it says nothing.
    func testWhatIsMissingIsAskedForByName() async throws {
        let server = InMemorySyncServer(), items = items
        server.createZone(SyncSample.library)
        try await Reader(server, "A").save(items[0], items[1])
        let reader = Reader(server, "B")
        func missing() async throws -> Set<SyncRecordName> {
            try await reader.transport.missingRecords(named: items, zone: SyncSample.library, permit: reader.permit())
        }
        var names = try await missing()
        XCTAssertEqual(names, Set(items.dropFirst(2)))
        for name in items.prefix(2) { server.deleteRecord(named: name.text, in: SyncSample.library) }
        reader.transport.unreadableRecords = [items[0].text: .networkUnavailable]
        names = try await missing()
        XCTAssertEqual(names, Set(items.dropFirst()))
    }

    func testOnlyAReadFromNoStateToTheEndIsOneOfTheWholeZone() async throws {
        let server = InMemorySyncServer(), items = items
        server.createZone(SyncSample.library)
        let writer = Reader(server, "writer"), reader = Reader(server, "reader")
        try await writer.save(items[0], items[1])
        let first = try await reader.fetch(), second = try await reader.fetch()
        XCTAssertEqual(first, named(items[0], items[1]))
        XCTAssertEqual(second, .changes)
        try await writer.save(items[2])
        let more = try await Reader(server, "reader", state: reader.state).fetch()
        XCTAssertEqual(more, .changes, "after a relaunch it goes on")

        server.deleteRecord(named: items[0].text, in: SyncSample.library)
        server.expireChangeTokens(in: SyncSample.library)
        let again = try await reader.fetch()
        XCTAssertEqual(again, named(items[1], items[2]), "an expired token starts over within the call")
    }

    func testAReadOfTheWholeZoneThatEndedEarlySaysSoNeither() async throws {
        let server = InMemorySyncServer(), items = items
        server.createZone(SyncSample.library)
        let writer = Reader(server, "writer"), reader = Reader(server, "reader")
        try await writer.save(items[0], items[1])
        reader.transport.pageSize = 1
        reader.transport.failNext(.fetch, with: .networkUnavailable, after: 1)
        let cut = try await reader.fetch(), rest = try await reader.fetch()
        XCTAssertNil(cut)
        XCTAssertEqual(rest, .changes, "it has read only the rest")
    }

    /// What it read before the token expired is not of the read that covers the zone.
    func testAnExpiredTokenInTheMiddleForgetsTheNamesBeforeIt() async throws {
        let server = InMemorySyncServer(), items = items
        server.createZone(SyncSample.library)
        let writer = Reader(server, "writer"), reader = Reader(server, "reader")
        try await writer.save(items[0], items[1])
        reader.transport.pageSize = 1
        reader.onStage = {
            reader.onStage = {}
            server.deleteRecord(named: items[0].text, in: SyncSample.library)
            server.expireChangeTokens(in: SyncSample.library)
        }
        let extent = try await reader.fetch()
        XCTAssertEqual(extent, named(items[1]))
    }

    func testTheEngineSaysSoWithTheNamesOfEveryPage() async throws {
        mac = makeMac(state: nil)
        let items = items
        cloudKit.onFetch = {
            $0.deliver(Self.signedIn, Self.state("1"), Self.page(items[0]), Self.state("2"),
                       .page(records: [SyncSample.record(items[1])], deletions: [SyncSample.id(items[2])]), Self.state("3"), Self.zoneRead, .didFetch)
        }
        _ = try await mac.fetch()
        XCTAssertEqual(mac.extent, named(items[0], items[1], items[2]))
        cloudKit.onFetch = { $0.deliver(Self.page(items[1]), Self.state("4"), Self.zoneRead, .didFetch) }
        _ = try await mac.fetch()
        XCTAssertEqual(mac.extent, .changes)

        mac = makeMac()
        cloudKit.onFetch = { [cloudKit] in
            if cloudKit.engineStates.last != .some(nil) {
                $0.deliver(Self.page(items[2]))
                throw CKError(.changeTokenExpired)
            }
            $0.deliver(Self.page(items[0]), Self.state("5"), Self.zoneRead, .didFetch)
        }
        _ = try await mac.fetch()
        XCTAssertEqual(mac.extent, named(items[0]))
    }

    /// An engine goes on where it was, also from a page after which no state could be committed.
    func testAnEngineThatHasHadAPageHasNotReadTheWholeZoneNextTime() async throws {
        for state in [nil, Self.state("1")] {
            mac = makeMac(state: nil)
            let items = items
            cloudKit.onFetch = {
                $0.deliver(Self.page(items[0]))
                if let state { $0.deliver(state) }
                $0.deliver(.zoneFetched(SyncSample.zone, CKError(.networkFailure)), .didFetch)
            }
            let failure = try await mac.fetch()
            XCTAssertEqual(failure, .networkUnavailable)
            XCTAssertNil(mac.extent)
            cloudKit.onFetch = { $0.deliver(Self.page(items[1]), Self.state("2"), Self.zoneRead, .didFetch) }
            _ = try await mac.fetch()
            XCTAssertEqual(mac.extent, .changes)
        }
    }

    func testAnEngineThatHasHadNothingOfTheZoneStartsOver() async throws {
        mac = makeMac(state: nil)
        let items = items
        cloudKit.onFetch = { $0.deliver(.zoneFetched(SyncSample.zone, CKError(.networkFailure)), .didFetch) }
        _ = try await mac.fetch()
        XCTAssertNil(mac.extent)
        cloudKit.onFetch = { $0.deliver(Self.page(items[1]), Self.state("2"), Self.zoneRead, .didFetch) }
        _ = try await mac.fetch()
        XCTAssertEqual(mac.extent, named(items[1]))
    }
}
