import AskKeyDevicesTestSupport
import AskKeyTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What credential sync says while the App runs, and when.
extension SyncServicesTests {
    // MARK: The account

    /// It syncs with the library's account alone. Another one opens the gate on a Mac without a paired phone, and keeps it
    /// closed on one whose phone was paired under the library's.
    func testOnlyTheLibrarysAccountStartsIt() async throws {
        for hasPhone in [false, true] {
            try await closeServices()
            try await startOver()
            let (_, b) = try await members()
            if hasPhone {
                let phone = SoftwareDeviceIdentity()
                try phone.freeze(platform: .iOS)
                var list = try PairedDeviceList(devices: [
                    PairedDevice(card: XCTUnwrap(phone.frozenCard), pairingID: XCTUnwrap(PairingID(rawValue: Data(repeating: 9, count: 16))),
                                 displayName: "Synthetic Phone", pairedAt: b.mac.clock.now())
                ])
                list.listAccount = Mac.account
                b.mac.library.keys.deviceItems[.pairedDevices] = try PairedDeviceListAuthentication.seal(
                    list, owner: b.mac.card, using: SymmetricKey(data: b.mac.library.keys.loadAppKey()))
            }
            b.mac.backend.accountState = .noAccount
            let gate = AsyncStream<Void>.makeStream(), checks = b.mac.backend.accountChecks
            b.mac.backend.accountAnswerGate = { for await _ in gate.stream {} }
            let launch = Task { await b.launch() }
            try await until("the account is checked") { b.mac.backend.accountChecks > checks && b.state == .waiting(.unknown) }
            b.mac.backend.accountAnswerGate = nil
            gate.continuation.finish()
            await launch.value
            try await until("nobody is signed in") { b.state == .waiting(.noAccount) }
            b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            await b.devices.refreshAccount()
            try await until("it is another account") { b.state == .waiting(.accountChanged) }
            XCTAssertEqual(b.devices.account, hasPhone ? .accountChanged : .available)
            b.devices.managementWindowDidOpen()
            b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
            await settle(b)
            XCTAssertEqual(b.log.events, [])
            b.mac.backend.accountState = .available(userRecordName: Mac.account)
            await b.devices.refreshAccount()
            try await rest(b, "it syncs")
            XCTAssertEqual(b.log.count(.made), 1)
            // Not the one wrapped for phone pairing, whose approval key signs for that alone.
            let coordinator = try XCTUnwrap(b.sync.running?.coordinator)
            let identity = Mirror(reflecting: await coordinator.signer()).descendant("base")
            XCTAssertTrue(identity as? SoftwareDeviceIdentity === b.mac.backend.restoredIdentities.last)
        }
    }

    // MARK: What only a person can end

    /// Each is said until what it is about is over: the status after a fetch or a send names it.
    func testWhatAPersonMustEndIsSaid() async throws {
        let cases: [(String, (Mac, SyncServicesMac) async throws -> Void, (SyncStatus) -> Bool, canEnd: Bool)] = [
            ("the storage is full", { _, b in
                b.mac.transport.failNext(.send, with: .quotaExceeded)
                try b.mac.create("SYNTHETIC-NEW")
            }, { $0.isOverQuota && $0.waitingCount == 1 }, true),
            ("the library is gone", { [self] _, b in
                server.deleteZone(Mac.libraryID)
                b.devices.screenDidUnlockOrWake()
            }, { $0.fetchFailure == .zoneMissing }, false),
            ("an update is needed", { [self] a, b in
                var newer = try record(try await a.rotate().recordName)
                newer.formatVersion = 2
                insert(newer)
                b.devices.screenDidUnlockOrWake()
            }, { $0.needsNewerVersion }, false),
        ]
        for (name, make, isSaid, canEnd) in cases {
            try await closeServices()
            try await startOver()
            let (a, b) = try await launched()
            XCTAssertEqual(b.status.map(isSaid), false, name)
            try await make(a, b)
            try await until(name) { b.status.map(isSaid) == true }
            b.devices.screenDidUnlockOrWake()
            if canEnd {
                try await rest(b, "it is over: \(name)") { b.status.map(isSaid) == false }
            } else {
                await settle(b)
                XCTAssertEqual(b.status.map(isSaid), true, name)
            }
            XCTAssertEqual(b.log.count(.made), 1, name)
        }
    }

    /// It is said while the call runs on, and no longer once it has returned, however long the next fetch takes.
    func testACallThatDidNotRespondIsOverOnceItReturns() async throws {
        let (_, b) = try await launched(), stuck = b.hold(.fetch, ignoringCancel: true)
        b.devices.screenDidUnlockOrWake()
        await stuck.reached()
        b.mac.awake.advance(by: .seconds(600))
        await stuck.cancelled()
        b.mac.awake.advance(by: .seconds(10))
        try await until("it was given up") { b.status?.fetchFailure == .timedOut }
        for _ in 0..<2 {
            b.devices.screenDidUnlockOrWake()
            try await until("the next one is refused") { b.status?.fetchFailure == .notResponding }
            await settle(b)
            XCTAssertEqual(b.status?.fetchFailure, .notResponding)
        }
        let next = b.hold(.fetch), returned = b.log.count(.returned)
        await stuck.release()
        try await until("it is over") { b.status.map { $0.fetchFailure == nil } == true }
        b.devices.screenDidUnlockOrWake()
        await next.reached()
        await settle(b)
        XCTAssertNil(b.status?.fetchFailure)
        XCTAssertEqual(b.log.count(.returned), returned)
        await next.release()
        try await rest(b, "it syncs again")
    }

    // MARK: When it is read

    /// The last sync of an earlier run shows before the first fetch ends, and a change here before it is sent.
    func testTheStatusShowsWhatIsStoredWhileAFetchRuns() async throws {
        let (_, b) = try await members(), make = try XCTUnwrap(b.mac.backend.syncTransport)
        var hold: InMemorySyncTransport.Hold?
        b.mac.backend.syncTransport = { state in
            MainActor.assumeIsolated {
                let transport = make(state)
                hold = b.mac.transport.holdNext(.fetch)
                return transport
            }
        }
        let last = try await b.mac.status.lastSync
        XCTAssertNotNil(last)
        b.mac.clock.advance(by: 100)
        await b.launch()
        await hold?.reached()
        try await until("it says so") { b.status?.lastSync == last }
        XCTAssertEqual(b.status?.waitingCount, 0)
        try b.mac.create("SYNTHETIC-NEW")
        try await until("the change waits") { b.status?.waitingCount == 1 }
        XCTAssertEqual(b.log.count(.returned), 0)
        await hold?.release()
        try await rest(b, "it is sent") { b.status?.lastSync == last?.addingTimeInterval(100) }
    }

    /// A fetch that read everything can still throw why the items could not be applied, and the status says that too.
    func testAnItemErrorOverACompleteFetchIsSaid() async throws {
        let (_, b) = try await launched()
        XCTAssertEqual(b.status?.isStorageFailing, false)
        for event in ["INSERT", "UPDATE"] {
            try b.mac.write("""
                CREATE TRIGGER "synthetic \(event)" BEFORE \(event) ON "sync_state" WHEN NEW."key" = 'last-sync'
                BEGIN SELECT RAISE(ABORT, 'synthetic'); END
                """)
        }
        b.devices.screenDidUnlockOrWake()
        try await until("the storage fails") { b.status?.isStorageFailing == true }
        XCTAssertNil(b.status?.fetchFailure)
        for event in ["INSERT", "UPDATE"] { try b.mac.write(#"DROP TRIGGER "synthetic \#(event)""#) }
        b.devices.screenDidUnlockOrWake()
        try await until("it is over") { b.status?.isStorageFailing == false }
    }
}
