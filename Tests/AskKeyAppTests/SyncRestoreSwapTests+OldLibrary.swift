import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The library that a restore has brought here: this Mac offers to delete it once nobody can need it any more, and does it
/// only when the person says so.
extension SyncRestoreSwapTests {
    /// R has restored A's library and founded its own. The person has not decided on a recovery key yet.
    private func restored() async throws -> SyncID {
        _ = try await library()
        try await openApp()
        let flow = try begin()
        _ = try await previewed(flow)
        await flow.restore()
        assertIsRestored(flow)
        return try await assertItIsFounded(with: [Self.one])
    }

    /// The same, and the person has declined a recovery key.
    private func offered() async throws -> SyncID {
        let library = try await restored()
        try declineRecoveryKey()
        try await assertItIsOffered()
        return library
    }

    private func assertItIsOffered(_ name: String = "", line: UInt = #line) async throws {
        try await until("it is offered \(name)", line: line) { app.status?.restoredLibrary?.libraryID == Mac.libraryID }
        XCTAssertEqual(app.status?.restoredLibrary?.members, ["A"], name, line: line)
        XCTAssertEqual(server.libraries.count, 2, name, line: line)
    }

    private func delete() async throws {
        try await app.sync.deleteRestoredLibrary(Mac.libraryID, authenticate: app.devices.environment.authenticate)
    }

    /// The old one is all that a written key opens until the new one has a key, and until everything here is in iCloud.
    func testWhenTheOldLibraryIsOffered() async throws {
        _ = try await restored()
        await settle(app)
        XCTAssertNil(app.status?.restoredLibrary, "the person has not decided on a recovery key")
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }

        let person = SyncRecoveryPerson(at: app.mac, services: app) { _ in }
        try await person.leaveUnsaved(person.creation)
        try await until("the key is unsaved") { app.status?.recoveryKey?.isUnsaved == true }
        XCTAssertNil(app.status?.restoredLibrary, "the key is unsaved")
        try await person.carryOut(.replace(try XCTUnwrap(app.status?.recoveryKey).statement, in: app.mac.vault))
        try await assertItIsOffered("with a key")

        let hold = app.hold(.send, at: .request)
        try app.mac.create("SYNTHETIC-NEW")
        try await until("a change waits") { app.status?.waitingCount == 1 }
        XCTAssertNil(app.status?.restoredLibrary, "a change waits")
        await hold.release()
        try await assertItIsOffered("everything is there")
    }

    /// Apple has lost something of the new library, or all of it, and nobody has put it back yet.
    func testNoOfferWhileTheNewLibraryIsDamaged() async throws {
        let library = try await offered(), names = server.records(in: library).map(\.name)
        let item = try XCTUnwrap(names.first { $0.hasPrefix("i_") }), looks = app.log.count(.read)
        // A read of the whole zone does not name it, and nobody hears whether it is there.
        server.withhold(from: "R") { $0 == item }
        server.expireChangeTokens(in: library)
        app.mac.transport.failNext(.missingRecords, with: .other)
        app.sync.hintReceived()
        try await until("a look has failed") { app.log.count(.read) > looks }
        await settle(app)
        XCTAssertEqual(app.status?.repairCount, 0)
        XCTAssertNil(app.status?.restoredLibrary)
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }
        server.release(to: "R")
        // A hint is heard ten seconds after the last one.
        app.mac.clock.advance(by: 10)
        app.sync.hintReceived()
        try await assertItIsOffered("it is there")

        app.log.onSend { _ in .init(error: .other, isSaved: false) }
        server.deleteRecord(named: item, in: library)
        app.mac.clock.advance(by: 10)
        app.sync.hintReceived()
        try await until("a record is missing") { app.status?.repairCount == 1 }
        XCTAssertEqual(app.status?.waitingCount, 0)
        XCTAssertNil(app.status?.restoredLibrary)
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }
        app.log.onSend(nil)
        app.mac.clock.advance(by: 3_600)
        app.sync.hintReceived()
        try await assertItIsOffered("it is whole again")

        server.deleteZone(library)
        app.mac.clock.advance(by: 10)
        app.sync.hintReceived()
        try await until("the library is missing") { app.status?.fetchFailure == .zoneMissing }
        XCTAssertNil(app.status?.restoredLibrary)
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }
        XCTAssertEqual(server.libraries, [Mac.libraryID])
        XCTAssertEqual(app.log.count(.deleteZone), 0)
    }

    /// CloudKit has the Found of the new library, and nothing else of it.
    func testTheOldLibraryStaysWhileTheNewOneIsFounded() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        _ = try await previewed(flow)
        var hold: InMemorySyncTransport.Hold?
        app.prepare { _ in hold = app.hold(.send, at: .reply) }
        let restoring = Task { await flow.restore() }
        try await until("the Found is sent") { hold != nil }
        await hold?.reached()
        try await interrupt(.gate)
        await hold?.release()
        await restoring.value
        try await goOn(after: .gate)
        XCTAssertEqual(try app.mac.vault.syncBinding()?.isMember, false)
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }
        XCTAssertEqual(server.libraries.count, 2)
        XCTAssertEqual(app.log.count(.deleteZone), 0)
        await flow.proceed()
        assertIsRestored(flow)
    }

    /// The consent is good for the management session in which it was given, also if the deletion has to wait for a fetch.
    func testADeletionThatWaitsForTooLong() async throws {
        _ = try await offered()
        let hold = app.hold(.fetch)
        app.sync.hintReceived()
        await hold.reached()
        let deleting = Task { try await self.delete() }
        try await until("it waits") { app.script.authenticationReasons.last == Self.deleting && SessionPolicy.isIdleExpiryHeld }
        app.mac.vault.endManagementSession()
        try app.mac.vault.beginManagementSession(using: .allow)
        await hold.release()
        await assertThrows(VaultError.managementAuthenticationRequired) { try await deleting.value }
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        XCTAssertEqual(app.log.count(.deleteZone), 0)
        try await assertItIsOffered()
    }

    func testDeletingTheOldLibrary() async throws {
        let library = try await offered()
        app.script.authenticationResults = [.cancelled, .failed]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await self.delete() }
        await assertThrows(DeviceIdentityError.authenticationFailed) { try await self.delete() }
        XCTAssertEqual(app.log.count(.deleteZone), 0)
        for error in [SyncTransportError.networkUnavailable, .rateLimited(retryAfter: nil), .other] {
            app.mac.transport.failNext(.deleteZone, with: error)
            await assertThrows(error) { try await self.delete() }
            try await assertItIsOffered("\(error)")
            app.mac.clock.advance(by: 3_600)
        }
        // CloudKit has deleted it, and only the answer is lost.
        app.mac.transport.failNext(.deleteZone, with: .networkUnavailable, after: 1)
        try await delete()
        XCTAssertEqual(server.libraries, [library])
        try await until("it is not offered any more") { app.status?.restoredLibrary == nil }
        XCTAssertNil(try app.mac.vault.syncBinding()?.restored)
        XCTAssertEqual(app.script.authenticationReasons.dropFirst().allSatisfy { $0 == Self.deleting }, true)
        try await assertItGoesOn(in: library)
    }

    func testKeepingTheOldLibrary() async throws {
        let library = try await offered(), there = server.records(in: Mac.libraryID)
        try app.sync.keepRestoredLibrary(Mac.libraryID)
        try await until("it is not offered any more") { app.status != nil && app.status?.restoredLibrary == nil }
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }
        try await interrupt(.relaunch)
        try await goOn(after: .relaunch)
        try await assertItGoesOn(in: library)
        // While anything waits, nothing would be offered either.
        try await until("all is confirmed") { app.status?.waitingCount == 0 }
        XCTAssertNil(app.status?.restoredLibrary)
        XCTAssertEqual(server.records(in: Mac.libraryID), there)
    }

    private func assertItGoesOn(in library: SyncID, line: UInt = #line) async throws {
        let count = server.records(in: library).count { $0.name.hasPrefix("i_") }
        try app.mac.create("SYNTHETIC-NEW")
        try await until("it syncs on", line: line) { server.records(in: library).count { $0.name.hasPrefix("i_") } == count + 1 }
    }

    /// It has something that did not come, so nobody is asked to delete it.
    func testAnIncompleteRestoreOffersNothing() async throws {
        let a = try await library()
        try a.create("SYNTHETIC-LOST")
        try await a.sync()
        let lost = try await onServer(a.item("SYNTHETIC-LOST"), for: a)
        insert(try await a.head(100, listing: [try XCTUnwrap(lost).listing]))
        server.deleteRecord(named: try name(a, "SYNTHETIC-LOST").text, in: Mac.libraryID)
        try await openApp()
        let flow = try begin(), preview = try await previewed(flow)
        XCTAssertEqual([preview.credentials, preview.missing], [1, 1])
        await flow.restore()
        assertIsRestored(flow)
        try await assertItIsFounded(with: [Self.one])
        try declineRecoveryKey()
        await settle(app)
        XCTAssertNil(try app.mac.vault.syncBinding()?.restored)
        XCTAssertNil(app.status?.restoredLibrary)
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await self.delete() }
        XCTAssertEqual(server.libraries.count, 2)
    }
}
