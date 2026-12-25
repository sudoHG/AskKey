import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Giving a founding up, which only CloudKit's answer may end once a Found was stored.
extension SyncFoundingTests {
    /// The person declines, or gives it up while the App asks.
    func testAConsentThatIsNotGiven() async throws {
        for stop in [stops[0], stops[3]] {
            let b = try await stopped(stop)
            try await relaunch(b)
            await assertThrows(DeviceIdentityError.authenticationCancelled) {
                try await b.sync.resumeFounding { _ in throw DeviceIdentityError.authenticationCancelled }
            }
            try await assertItWaits(b, stop.name)
            do {
                try await b.sync.resumeFounding { founding in
                    let isGone = try await b.sync.endFounding()
                    XCTAssertTrue(isGone, stop.name)
                    return try await b.mac.grant(founding.operation)
                }
                XCTFail("it was given up: \(stop.name)")
            } catch {}
            try await assertItIsGone(b, stop.name)
            XCTAssertEqual(records("s_"), [], stop.name)
        }
    }

    /// Before the Found was stored it goes at once, and after that once CloudKit has said that it is not there. With the
    /// Found in CloudKit the library stays, and is offered again.
    func testGivingAFoundingUp() async throws {
        for stop in stops {
            for pause in Pause.allCases {
                let name = "\(stop.name), \(pause.rawValue)", b = try await stopped(stop)
                try await self.pause(b, pause)
                let made = b.log.count(.made), sends = b.log.count(.send)
                let isGone = try await b.sync.endFounding()
                XCTAssertEqual(isGone, !stop.isSaved, name)
                XCTAssertEqual(b.log.count(.made), made + (stop.isStored && pause != .nothing ? 1 : 0), name)
                XCTAssertEqual(b.log.count(.send), sends, "it sends nothing: \(name)")
                XCTAssertEqual(records("s_").count, stop.isSaved ? 1 : 0, name)
                if stop.isSaved {
                    try await assertItWaits(b, name)
                    let consents = try await resume(b)
                    XCTAssertEqual(consents, 0, name)
                } else {
                    try await assertItIsGone(b, name)
                    let again = try await b.sync.endFounding()
                    XCTAssertTrue(again, name)
                    try await found(b)
                }
                try await assertItIsFounded(b, name)
            }
        }
    }

    /// No answer is no reason to let go of it: only a complete read says that the Found is not there.
    func testAFoundingStaysWhileCloudKitDoesNotAnswer() async throws {
        for call in [InMemorySyncTransport.Call.fetchRecords, .scanZone] {
            for error in [SyncTransportError.networkUnavailable, .timedOut, .accountUnavailable, .rateLimited(retryAfter: 60), .other] {
                let b = try await stopped(stops[3]), rows = try b.mac.rows(), name = "\(call) \(error)"
                b.mac.transport.failNext(call, with: error)
                await assertThrows(error) { try await b.sync.endFounding() }
                try await assertItWaits(b, name)
                XCTAssertEqual(try b.mac.rows(), rows, name)
                b.mac.clock.advance(by: 60)
                let isGone = try await b.sync.endFounding()
                XCTAssertTrue(isGone, name)
                try await assertItIsGone(b, name)
            }
        }
    }

    /// With its zone, the Found is gone too, and nobody can be in the library.
    func testAFoundingGoesWithItsZone() async throws {
        let b = try await stopped(stops[4])
        server.deleteZone(Mac.libraryID)
        let isGone = try await b.sync.endFounding()
        XCTAssertTrue(isGone)
        try await assertItIsGone(b)
    }

    /// The Found without the tip that names it: the library is there all the same, and the next try writes the tip.
    func testAFoundWithoutItsTipStays() async throws {
        let b = try await stopped(stops[4]), stored = try XCTUnwrap(b.mac.stored)
        server.deleteRecord(named: SyncRecordName.tip.text, in: Mac.libraryID)
        let isGone = try await b.sync.endFounding()
        XCTAssertFalse(isGone)
        XCTAssertEqual(try b.mac.stored, stored)
        try await assertItWaits(b, "without a tip")
        let consents = try await resume(b)
        XCTAssertEqual(consents, 1)
        try await assertItIsFounded(b)
        XCTAssertEqual(try b.mac.admission, try SyncStatement(bytes: stored).digest)
    }

    /// While a call is out. The consent ends at once, so a Found that the server has not heard of is not sent any more, and
    /// one that it has keeps the library.
    func testGivingAFoundingUpWhileItRuns() async throws {
        let cases: [(name: String, call: InMemorySyncTransport.Call, point: InMemorySyncTransport.Hold.Point, isGone: Bool)] = [
            ("the zone is made", .createZone, .reply, true),
            ("the Found is about to go", .send, .request, true),
            ("the Found has gone", .send, .reply, false),
        ]
        for (name, call, point, isGone) in cases {
            try await closeServices()
            try await startOver()
            let b = try await founder()
            var hold: InMemorySyncTransport.Hold?
            b.prepare { _ in hold = b.hold(call, at: point, ignoringCancel: true) }
            let found = Task { try await self.found(b) }
            try await until("the call is out: \(name)") { hold != nil }
            await hold?.reached()
            let ending = Task { try await b.sync.endFounding() }
            for _ in 0..<200 { await Task.yield() }
            await hold?.release()
            do {
                try await found.value
                XCTFail("it was given up: \(name)")
            } catch {}
            let result = try await ending.value
            XCTAssertEqual(result, isGone, name)
            XCTAssertEqual(records("s_").count, isGone ? 0 : 1, name)
            if isGone { try await assertItIsGone(b, name) } else { try await assertItWaits(b, name) }
        }
    }

    /// A library that stands is no founding to give up.
    func testALibraryIsNotGivenUp() async throws {
        let b = try await founder()
        let isGone = try await b.sync.endFounding()
        XCTAssertTrue(isGone, "there is none")
        try await found(b)
        try await assertItIsFounded(b)
        let binding = try b.mac.vault.syncBinding(), isStillGone = try await b.sync.endFounding()
        XCTAssertFalse(isStillGone)
        XCTAssertEqual(try b.mac.vault.syncBinding(), binding)
        XCTAssertTrue(b.isRunning)
    }
}
