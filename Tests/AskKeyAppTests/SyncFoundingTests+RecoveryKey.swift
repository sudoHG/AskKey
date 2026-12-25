import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The recovery key that a founder is offered, created over the App's device services (credential-sync spec → Recovery key,
/// rotation and restore → Create).
extension SyncFoundingTests {
    private func offers(_ mac: Mac) throws -> Bool { try XCTUnwrap(mac.vault.syncBinding()).offersRecoveryKey == true }

    /// B has founded a library.
    private func founded() async throws -> (b: SyncServicesMac, person: SyncRecoveryPerson) {
        let b = try await founder()
        try await found(b)
        try await assertItIsFounded(b)
        return (b, SyncRecoveryPerson(at: b.mac, services: b) { _ in })
    }

    /// A Create that sets nothing leaves the offer. One that did ends it at once, and the status says at once that the key is
    /// saved.
    func testTheOfferEndsWithAKey() async throws {
        let (b, person) = try await founded()
        person.answer = .cancelled
        var flow = try person.begin(person.creation)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .ended(.cancelled))
        person.answer = .authenticated(.allow)
        flow = try person.begin(person.creation)
        b.mac.transport.failNext(.send, with: .timedOut)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .unfinished)
        flow.end()
        try await relaunch(b)
        person.openApp()
        try await rest(b, "it syncs again", made: 2)
        XCTAssertTrue(try offers(b.mac))
        XCTAssertNil(b.status?.recoveryKey)

        flow = try person.begin(person.creation)
        await person.proceed(flow)
        XCTAssertEqual(flow.phase, .showing)
        XCTAssertFalse(try offers(b.mac))
        try await rest(b, "it is said to be unsaved", made: 2) { b.status?.recoveryKey?.isUnsaved == true }
        XCTAssertEqual(b.status?.recoveryKey?.isInCloud, true)
        // No reading of the status is on its way any more that would say it too.
        await settle(b)
        let events = b.log.events
        await person.confirm(flow)
        XCTAssertEqual(flow.phase, .ended(.done))
        try await until("it is said to be saved") { b.status?.recoveryKey?.isUnsaved == false }
        XCTAssertEqual(b.log.events, events)
    }

    /// The person tries again after sync was stopped, and another coordinator goes on with the statement under the same consent.
    func testACreateGoesOnWithAnotherCoordinator() async throws {
        for isSaved in [false, true] {
            try await closeServices()
            try await startOver()
            let (b, person) = try await founded(), flow = try person.begin(person.creation)
            b.mac.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .unfinished)
            await b.devices.accountMayHaveChanged()
            await person.proceed(flow)
            XCTAssertEqual(flow.phase, .showing, "\(String(describing: flow.failure))")
            XCTAssertEqual(b.log.count(.made), 2)
            XCTAssertEqual(person.reasons.count, 1)
            XCTAssertEqual(records("s_").count, 2)
            XCTAssertFalse(try offers(b.mac))
            await person.confirm(flow)
            XCTAssertEqual(flow.phase, .ended(.done))
        }
    }

    /// Sync stops while the key is on screen, as when the account is signed out. The person has the key all the same.
    func testAKeyIsConfirmedWhileNothingRuns() async throws {
        let (b, person) = try await founded(), flow = try person.begin(person.creation)
        await person.proceed(flow)
        b.mac.backend.accountState = .noAccount
        await b.devices.accountMayHaveChanged()
        try await until("nothing runs") { b.sync.running == nil && b.state == .waiting(.noAccount) }
        XCTAssertEqual(flow.phase, .showing)
        await person.confirm(flow)
        XCTAssertEqual(flow.phase, .ended(.done))
        XCTAssertEqual(try b.mac.vault.syncRecoveryRows(current: nil).unsaved, [])
    }

    /// **Later** ends it for good, and changes nothing else.
    func testLaterEndsTheOffer() async throws {
        let (b, person) = try await founded(), before = try XCTUnwrap(b.mac.vault.syncBinding())
        try b.mac.vault.endSyncRecoveryKeyOffer()
        XCTAssertFalse(try offers(b.mac))
        var after = try XCTUnwrap(b.mac.vault.syncBinding())
        after.offersRecoveryKey = true
        XCTAssertEqual(after, before)
        let rows = try b.mac.rows()
        try b.mac.vault.endSyncRecoveryKeyOffer()
        XCTAssertEqual(try b.mac.rows(), rows)
        try await relaunch(b)
        person.openApp()
        try await rest(b, "it syncs again", made: 2)
        XCTAssertFalse(try offers(b.mac))
        try await person.carryOut(person.creation)
    }

    /// The first key ends it whoever set it, also if that one is gone before the founder hears of it. Nobody else is offered one.
    func testAKeyOfAnotherMemberEndsTheOffer() async throws {
        for removes in [false, true] {
            try await closeServices()
            try await startOver()
            let (b, _) = try await founded(), a = try await join(b), person = SyncRecoveryPerson(at: a) { _ in }
            XCTAssertTrue(try offers(b.mac))
            XCTAssertFalse(try offers(a))
            try await person.carryOut(person.creation)
            if removes { try await person.carryOut(person.removal) }
            XCTAssertTrue(try offers(b.mac))
            try await b.mac.coordinator.refresh()
            XCTAssertFalse(try offers(b.mac), "removes \(removes)")
        }
    }
}
