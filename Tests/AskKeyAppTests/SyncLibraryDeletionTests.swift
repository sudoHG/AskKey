import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// *Delete Synced Library from iCloud* (credential-sync spec → Removal, leaving, erase and reset). C deletes with the App's
/// device services, and A and B find the library gone. Synthetic values only.
final class SyncLibraryDeletionTests: SyncServicesTestCase {
    private func deletion(_ c: SyncServicesMac) throws -> SyncLibraryDeletion { try XCTUnwrap(c.devices.syncDeletion) }

    private func launched() async throws -> (c: SyncServicesMac, others: [Mac]) {
        try await closeServices()
        try await startOver()
        let macs = try await synced(["A", "B", "C"])
        return (try await launch(on: macs[2]), Array(macs[..<2]))
    }

    /// The library is gone, C's binding has ended as after a Leave, and C and the others keep what they have.
    private func assertItIsDeleted(_ c: SyncServicesMac, _ others: [Mac], keeping own: [String], prompts: Int = 1, _ message: String = "",
                                   line: UInt = #line) async throws {
        XCTAssertEqual(try deletion(c).state, .deleted, message, line: line)
        try await until("it is in no library: \(message)", line: line) { c.state == .ended(.left) }
        XCTAssertFalse(server.libraries.contains(Mac.libraryID), message, line: line)
        XCTAssertEqual(try c.mac.credentials, own, message, line: line)
        XCTAssertNil(try c.mac.stored, message, line: line)
        XCTAssertEqual(c.script.authenticationReasons, .init(repeating: ManagementAuthenticationAction.deleteSyncedLibrary.reasonKey, count: prompts),
                       message, line: line)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, message, line: line)
        for mac in others {
            let before = try mac.credentials
            await assertThrows(SyncTransportError.zoneMissing, line: line) { try await mac.coordinator.refresh() }
            let failure = try await mac.coordinator.status.fetchFailure
            XCTAssertEqual(failure, .zoneMissing, message, line: line)
            XCTAssertEqual(try mac.credentials, before, message, line: line)
            XCTAssertEqual(try mac.vault.syncBinding()?.isMember, true, message, line: line)
        }
        try deletion(c).dismiss()
        XCTAssertEqual(try deletion(c).state, .idle, message, line: line)
    }

    /// With an answer, or with the library gone from the list although the answer was lost.
    func testItIsDeleted() async throws {
        for isLost in [false, true] {
            let (c, others) = try await launched(), own = try c.mac.credentials
            if isLost { c.mac.transport.failNext(.deleteZone, with: .timedOut, after: 1) }
            try await deletion(c).delete()
            XCTAssertEqual(c.log.count(.listZones), isLost ? 1 : 0)
            try await assertItIsDeleted(c, others, keeping: own, "lost: \(isLost)")
        }
    }

    /// The library is there after all, or nobody can say whether it is. Nothing ends, and the next try deletes it.
    func testWithoutAnAnswer() async throws {
        for hasList in [true, false] {
            let (c, others) = try await launched(), own = try c.mac.credentials, name = "a list: \(hasList)"
            // Without the list, the library may be gone or not.
            c.mac.transport.failNext(.deleteZone, with: .networkUnavailable, after: hasList ? 0 : 1)
            if !hasList { c.mac.transport.failNext(.libraryZones, with: .networkUnavailable) }
            try await deletion(c).delete()
            XCTAssertEqual(try deletion(c).state, .failed(.failed(.networkUnavailable)), name)
            XCTAssertEqual(try c.mac.vault.syncBinding()?.isMember, true, name)
            XCTAssertTrue(c.isRunning, name)
            // CloudKit is left alone for a while.
            c.mac.clock.advance(by: 60)
            try await deletion(c).delete()
            try await assertItIsDeleted(c, others, keeping: own, prompts: 2, name)
        }
    }

    /// Nothing else has to work: a freeze, an open fork, a full iCloud, an upload that does not end, a newer format and a
    /// counter mark that does not open. That one goes as after any end on this Mac.
    func testInEveryState() async throws {
        let cases: [(String, @MainActor (SyncServicesMac, [Mac]) async throws -> Void)] = [
            ("a freeze", { [self] c, others in
                insert(try await others[0].head(1_000, at: 9, digest: Mac.digest("other")))
                c.devices.screenDidUnlockOrWake()
                try await until("it is frozen") { c.status?.freeze == .differs || c.status?.freeze == .ahead }
            }),
            ("an open fork", { [self] c, others in
                _ = try await fork(others[0], { try await others[0].rotate() }, { try await others[1].rotate() })
                c.devices.screenDidUnlockOrWake()
                try await until("the fork is here") { c.status?.freeze == .fork }
            }),
            ("a full iCloud", { [self] c, _ in
                c.log.onSend { _ in .init(error: .quotaExceeded, isSaved: false) }
                try c.mac.create("SYNTHETIC-NEW")
                try await until("it says so") { c.status?.isOverQuota == true }
            }),
            ("an upload", { [self] c, _ in
                let hold = c.hold(.send, at: .request)
                try c.mac.change("SYNTHETIC-C", to: large())
                await hold.reached()
            }),
            ("a newer format", { [self] c, others in
                var newer = try record(try await others[0].rotate().recordName)
                newer.formatVersion = 2
                insert(newer)
                c.devices.screenDidUnlockOrWake()
                try await until("it says so") { c.status?.needsNewerVersion == true }
            }),
            ("a refused counter mark", { [self] c, _ in
                c.mac.library.keys.deviceItems[.syncWriterMark] = Data([0])
                c.devices.screenDidUnlockOrWake()
                try await until("it says so") { c.status?.isCounterMarkRefused == true }
            }),
        ]
        for (name, make) in cases {
            let (c, others) = try await launched()
            try await make(c, others)
            let own = try c.mac.credentials, mark = c.mac.library.keys.deviceItems[.syncWriterMark]
            try await deletion(c).delete()
            try await assertItIsDeleted(c, name == "a newer format" ? [] : others, keeping: own, name)
            XCTAssertEqual(c.mac.library.keys.deviceItems[.syncWriterMark], name == "a refused counter mark" ? nil : mark, name)
        }
    }

    /// The prompt is cancelled, or the management session ends before its turn has come. Nothing was asked of CloudKit.
    func testNothingIsDeletedWithoutTheConsent() async throws {
        let (c, _) = try await launched()
        c.script.authenticationResults = [.cancelled]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await deletion(c).delete() }
        XCTAssertEqual(try deletion(c).state, .idle)

        c.script.duringAuthentication = { c.mac.vault.endManagementSession() }
        await assertThrows(VaultError.managementAuthenticationRequired) { try await deletion(c).delete() }
        c.script.duringAuthentication = nil
        try c.mac.vault.beginManagementSession(using: .accepted)

        // It waits for its turn behind a statement of this Mac's.
        let hold = c.hold(.fetchRecords, at: .request)
        let rotate = Task { try await c.sync.withCoordinator { try await $0.append { SyncJoinTestCase.rotation($0) } } }
        await hold.reached()
        let delete = Task { try await deletion(c).delete() }
        try await until("it waits") { try deletion(c).state == .running }
        c.mac.vault.endManagementSession()
        await hold.release()
        _ = try await rotate.value
        try await delete.value
        XCTAssertEqual(try deletion(c).state, .idle)
        XCTAssertEqual(c.log.count(.deleteZone), 0)
        XCTAssertEqual(try c.mac.vault.syncBinding()?.isMember, true)
    }

    /// Where sync does not run, nobody is asked. A second call while one runs does nothing.
    func testWhenItIsRefused() async throws {
        let (c, others) = try await launched(), own = try c.mac.credentials
        let hold = c.hold(.deleteZone, at: .request), first = Task { try await deletion(c).delete() }
        await hold.reached()
        try await deletion(c).delete()
        try deletion(c).dismiss()
        XCTAssertEqual(try deletion(c).state, .running)
        await hold.release()
        try await first.value
        try await assertItIsDeleted(c, others, keeping: own)
        await assertThrows(SyncLibraryObstacle.unavailable(.ended(.left))) { try await deletion(c).delete() }
        XCTAssertEqual(c.script.authenticationReasons.count, 1)
    }

    /// The App quits between the deletion and the end of the binding. The library is gone then, as for every other Mac.
    func testAQuitAfterTheDeletion() async throws {
        let (c, _) = try await launched(), hold = c.hold(.deleteZone, at: .reply), delete = Task { try await deletion(c).delete() }
        await hold.reached()
        await c.quit()
        try await delete.value
        XCTAssertEqual(try c.mac.vault.syncBinding()?.isMember, true)
        try await launchAgain(c)
        try await until("the library is gone") { try XCTUnwrap(c.devices.syncLeaving).way == .onThisMacOnly(.libraryGone) }
        XCTAssertEqual(try deletion(c).state, .idle)
    }
}
