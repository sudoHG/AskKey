import AskKeyTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Credential sync while the App runs: what starts and ends it, that nothing is written after a stop, and what it says
/// (credential-sync spec → Transport seam → Lifetime; Sending → Schedule). The App's device services run over a fake
/// backend and the in-memory transport. Synthetic values only.
final class SyncServicesTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    private var opened: [SyncServicesMac] = []

    override func tearDown() async throws {
        try await closeServices()
        try await super.tearDown()
    }

    func closeServices() async throws {
        for services in opened { await services.quit() }
        opened = []
    }

    func services(on mac: Mac) -> SyncServicesMac {
        let services = SyncServicesMac(mac)
        opened.append(services)
        return services
    }

    /// A Mac with an identity, in no library.
    func alone() throws -> SyncServicesMac {
        let mac = try mac("B")
        try mac.storeIdentity()
        return services(on: mac)
    }

    /// A founds a library with a credential, and B is a member with one of its own. B's services are not launched yet.
    func members() async throws -> (a: Mac, b: SyncServicesMac) {
        let a = try mac("A"), b = try mac("B")
        try b.storeIdentity()
        try await a.found()
        try await a.add(b)
        try await b.join(addedBy: a)
        try a.create("SYNTHETIC-A")
        try b.create("SYNTHETIC-B")
        for mac in [a, b, a] { try await mac.sync() }
        return (a, services(on: b))
    }

    /// The same, once B's services have synced after a launch.
    func launched() async throws -> (a: Mac, b: SyncServicesMac) {
        let (a, b) = try await members()
        await b.launch()
        try await rest(b, "B has synced")
        return (a, b)
    }

    /// Waits until B has nothing left to do, over the transport that was made as number `made`, and `condition` holds.
    func rest(_ b: SyncServicesMac, _ what: String, made: Int = 1, line: UInt = #line, where condition: () throws -> Bool = { true }) async throws {
        try await until(what, line: line) {
            guard try b.log.count(.made) == made && condition() else { return false }
            return await b.isIdle
        }
    }

    /// Lets everything that was started on the main actor and in the actors run as far as it can.
    func settle(_ services: SyncServicesMac) async {
        for _ in 0..<200 { await Task.yield() }
        await services.sync.ended()
        for _ in 0..<200 { await Task.yield() }
    }

    // MARK: A Mac in no library

    /// It behaves as before there was sync: nothing makes a transport, whatever happens, and nothing of sync's is stored.
    func testAMacInNoLibraryMakesNoTransport() async throws {
        let b = try alone()
        XCTAssertEqual(SyncServices(vault: b.mac.vault, backend: b.mac.backend) { _ in }.state, .undetermined, "before it was asked")
        _ = try b.mac.vault.createTextCredential(.init(name: "SYNTHETIC-OWN", value: "synthetic-value"), using: .allow)
        try b.mac.recycle("SYNTHETIC-OWN")
        try b.mac.expire("SYNTHETIC-OWN")
        await b.launch()
        XCTAssertEqual(b.devices.account, .available)
        b.devices.screenDidUnlockOrWake()
        b.devices.managementWindowDidOpen()
        b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
        b.devices.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: b.mac.identity.base.deviceID))
        XCTAssertEqual(try b.mac.vault.purgeExpiredRecycledCredentials().count, 1, "at once, as without sync")
        await b.devices.devicesOpened()
        let checks = b.mac.backend.accountChecks
        b.mac.backend.signalAccountChange()
        try await until("the account is checked again") { b.mac.backend.accountChecks > checks && b.devices.account == .available }
        await settle(b)
        XCTAssertEqual(b.state, .noLibrary)
        XCTAssertEqual(try b.mac.rows().filter { $0.hasPrefix("sync_") }, [])
        XCTAssertEqual(b.mac.syncKeychainItems, [:])
        b.devices.identityBecameUnusable()
        let isReset = await b.devices.resetIdentity()
        XCTAssertTrue(isReset)
        try b.erase()
        await settle(b)
        XCTAssertEqual(b.state, .undetermined)
        XCTAssertEqual(b.log.events, [])
    }

    /// Most Macs have never paired a phone either, and so have no identity. Nothing asks CloudKit for anything there.
    func testAMacWithoutAnIdentityAsksCloudKitForNothing() async throws {
        let b = services(on: try mac("B")), backend = b.mac.backend, polls = OSAllocatedUnfairLock(initialState: 0)
        backend.beforeFetch = { polls.withLock { $0 += 1 } }
        _ = try b.mac.vault.createTextCredential(.init(name: "SYNTHETIC-OWN", value: "synthetic-value"), using: .allow)
        try b.mac.recycle("SYNTHETIC-OWN")
        try b.mac.expire("SYNTHETIC-OWN")
        let steps: [(String, () async throws -> Void)] = [
            ("a launch", { await b.launch() }),
            ("a hint for sync", { b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint) }),
            ("a hint for the inbox", {
                b.devices.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: b.mac.identity.base.deviceID))
            }),
            ("a wake", { b.devices.screenDidUnlockOrWake() }),
            ("the window", { b.devices.managementWindowDidOpen() }),
            ("a purge", { XCTAssertEqual(try b.mac.vault.purgeExpiredRecycledCredentials().count, 1) }),
            ("a change of the account", { backend.signalAccountChange() }),
            ("a check", { await b.devices.devicesOpened() }),
            ("an erase", { try b.erase() })
        ]
        for (name, step) in steps {
            try await step()
            await settle(b)
            XCTAssertEqual(b.state, name == "an erase" ? .undetermined : .noLibrary, name)
            XCTAssertEqual(b.log.events, [], name)
            XCTAssertEqual(backend.accountChecks, 0, name)
            XCTAssertEqual(polls.withLock { $0 }, 0, name)
            XCTAssertEqual([backend.preparedInboxes, backend.removedInboxes], [[], []], name)
            XCTAssertTrue(backend.transport.namedFetchRequests.isEmpty && backend.transport.sentEnvelopes.isEmpty, name)
            XCTAssertEqual(b.script.pushRegistrations, 0, name)
            XCTAssertEqual(b.mac.library.keys.deviceItems, [:], name)
            guard name != "an erase" else { continue }
            // Every Mac has the clocks of its Recycle Bin.
            XCTAssertEqual(try b.mac.rows(without: ["sync_recycle"]).filter { $0.hasPrefix("sync_") }, [], name)
        }
    }

    /// Nor does one whose binding stands for nothing that could sync, or whose vault could not be prepared for sync, and the
    /// state says why.
    func testWhatDoesNotStart() async throws {
        let cases: [(String, SyncServicesState, (Mac) throws -> Void)] = [
            ("a founding that nothing carries on", .unfinished, {
                _ = try $0.vault.beginSyncBinding(libraryID: Mac.libraryID, userRecordName: Mac.account)
            }),
            ("a payload that this build does not know", .unreadable, {
                try $0.vault.store.writeSyncTables { try $0.setState(.binding, Data([0])) }
            }),
            ("a row that does not open", .unreadable, {
                _ = try $0.vault.beginSyncBinding(libraryID: Mac.libraryID, userRecordName: Mac.account)
                try $0.write(#"UPDATE "sync_state" SET "sealed" = x'00'"#)
            }),
            ("a vault that 0004 failed on", .storageUnavailable, { try $0.vault.store.syncSchema = .beforeSync }),
        ]
        for (name, expected, prepare) in cases {
            try await closeServices()
            try await startOver()
            let b = try alone()
            try prepare(b.mac)
            await b.launch()
            try await until(name) { b.state == expected }
            b.devices.screenDidUnlockOrWake()
            b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
            await settle(b)
            XCTAssertEqual(b.state, expected, name)
            XCTAssertEqual(b.log.events, [], name)
        }
    }

    /// A member that cannot start: what it has stored for the transport does not open, which is said and logged, or the
    /// backend has no transport for sync, which is neither. Once that is over, the next trigger starts it.
    func testAMemberThatCannotStart() async throws {
        for isStored in [true, false] {
            try await closeServices()
            try await startOver()
            let (_, b) = try await members(), backend = b.mac.backend, make = backend.syncTransport
            if isStored {
                XCTAssertNotNil(try b.mac.vault.syncTransportState())
                try b.mac.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = 'transport'"#)
            } else {
                backend.syncTransport = nil
            }
            await b.launch()
            await settle(b)
            XCTAssertEqual(b.state, isStored ? .unreadable : .waiting(.unknown))
            XCTAssertEqual(b.script.loggedEvents.contains(.syncStartFailed), isStored)
            XCTAssertEqual(b.log.events, [])
            if isStored { try b.mac.vault.store.writeSyncTables { try $0.deleteState(.transport) } } else { backend.syncTransport = make }
            b.devices.screenDidUnlockOrWake()
            try await rest(b, "it syncs")
        }
    }

    // MARK: Triggers

    /// A launch, a wake, an unlock, the management window and a hint each bring what is new, over the same transport.
    func testAMemberFetchesOnEachTrigger() async throws {
        let (a, b) = try await members()
        let triggers: [(String, () async -> Void)] = [
            ("launch", {
                await b.launch()
                self.installHost(b.devices)
            }),
            ("wake or unlock", { DeviceServicesHost.receive(.unlockOrWake) }),
            ("window", { DeviceServicesHost.receive(.managementWindowOpened) }),
            ("hint", { DeviceServicesHost.receive(.push(FakeDeviceServicesBackend.syncPushHint)) }),
        ]
        for (name, trigger) in triggers {
            try a.create("SYNTHETIC-\(name)")
            try await a.sync()
            let credentials = try a.credentials
            await trigger()
            try await rest(b, "B has it after: \(name)") { try b.mac.credentials == credentials }
        }
        XCTAssertEqual(b.log.count(.made), 1)
        XCTAssertEqual(b.log.count(.scan), 0)
    }

    /// A push for the inbox is none for the library, and the other way round.
    func testEachPushFetchesWhatItIsFor() async throws {
        let (_, b) = try await launched(), fetches = b.log.count(.fetch), polls = OSAllocatedUnfairLock(initialState: 0)
        b.mac.backend.beforeFetch = { polls.withLock { $0 += 1 } }
        b.devices.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: b.mac.identity.base.deviceID))
        try await until("the inbox is polled") { polls.withLock { $0 } == 1 }
        await settle(b)
        XCTAssertEqual(b.log.count(.fetch), fetches)
        b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
        try await until("the library is fetched") { b.log.count(.fetch) == fetches + 1 }
        await settle(b)
        XCTAssertEqual(polls.withLock { $0 }, 1)
    }

    /// A change here goes out at once, and so does one made while nothing ran, after the next start.
    func testALocalChangeIsSent() async throws {
        let (a, b) = try await launched()
        try b.mac.create("SYNTHETIC-now")
        try await rest(b, "it is sent")
        try await a.sync()
        XCTAssertEqual(try a.credentials, try b.mac.credentials)
        await b.quit()
        try b.mac.create("SYNTHETIC-later")
        await b.launch()
        try await rest(b, "that one is sent", made: 2)
        try await a.sync()
        XCTAssertEqual(try a.credentials, try b.mac.credentials)
        XCTAssertEqual(try a.credentials.count, 4)
    }

    /// The purge at the App's launch comes before the services, finds nobody to ask, and purges nothing. The next one, with
    /// the services there, purges after a fetch.
    func testAMembersPurgeWaitsForTheServices() async throws {
        let (_, b) = try await expired(), all = try b.mac.credentials
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(try b.mac.vault.purgeExpiredRecycledCredentials(), [])
        XCTAssertEqual(try b.mac.credentials, all, "before the services exist")
        await b.launch()
        try await rest(b, "B has synced")
        XCTAssertEqual(try b.mac.credentials, all, "nobody remembers that purge")
        let fetches = b.log.count(.fetch)
        XCTAssertEqual(try b.mac.vault.purgeExpiredRecycledCredentials(), [], "not by the caller")
        try await until("it is purged") { try b.mac.credentials.count == 1 }
        XCTAssertGreaterThan(b.log.count(.fetch), fetches)
    }

    /// A binding that does not open is not one of a Mac in no library: nothing is purged, before and after a launch. Once it
    /// opens again, the next trigger starts what did not.
    func testNothingIsPurgedOverABindingThatDoesNotOpen() async throws {
        for isPayload in [true, false] {
            try await closeServices()
            try await startOver()
            let (_, b) = try await expired(), all = try b.mac.credentials, store = try b.mac.vault.store
            let binding = try XCTUnwrap(store.readSyncTables { try $0.state(.binding) })
            if isPayload {
                try store.writeSyncTables { try $0.setState(.binding, Data([0])) }
            } else {
                try b.mac.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = 'binding'"#)
            }
            _ = try? b.mac.vault.purgeExpiredRecycledCredentials()
            await b.launch()
            try await until("it says so") { b.state == .unreadable }
            _ = try? b.mac.vault.purgeExpiredRecycledCredentials()
            await settle(b)
            XCTAssertEqual(try b.mac.credentials, all, "payload: \(isPayload)")
            XCTAssertEqual(b.log.events, [], "payload: \(isPayload)")
            try store.writeSyncTables { try $0.setState(.binding, binding) }
            b.devices.screenDidUnlockOrWake()
            try await rest(b, "it syncs")
        }
    }

    /// B's credential has been in its Recycle Bin for longer than thirty days, and B's own coordinator has stopped.
    private func expired() async throws -> (a: Mac, b: SyncServicesMac) {
        let (a, b) = try await members()
        try b.mac.recycle("SYNTHETIC-B")
        try await b.mac.sync()
        try b.mac.expire("SYNTHETIC-B")
        await b.mac.coordinator.stop()
        return (a, b)
    }
}
