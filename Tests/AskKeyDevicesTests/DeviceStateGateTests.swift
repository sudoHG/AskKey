import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

final class DeviceStateGateTests: XCTestCase {
    func testOnlyNewestVerificationCanOpenTraffic() throws {
        let access = DeviceUpgradeAccess()
        XCTAssertThrowsError(try access.permit())
        let first = access.beginRecheck()
        access.invalidateAccount()
        let second = access.beginRecheck()
        let third = access.beginRecheck()
        for old in [first, second] {
            XCTAssertFalse(access.finishRecheck(old, account: "a") { XCTFail("stale storage verification"); return true })
        }
        XCTAssertTrue(access.finishRecheck(third, account: "a") { true })
        let permit = try access.permit()
        let checking = access.beginRecheck()
        access.invalidateStorage()
        XCTAssertFalse(access.finishRecheck(checking, account: "a") { true })
        XCTAssertFalse(permit.isValid)
        XCTAssertTrue(access.finishRecheck(access.beginRecheck(), account: "a") { true })
        XCTAssertFalse(permit.isValid)
    }

    func testDisabledGenerationCannotAuthorizeAFetchAfterRecovery() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        let access = mac.messenger.upgradeAccess
        access.invalidateAccount()
        let disabled = access.generation
        harness.transport.onZoneFetch = { XCTFail("disabled zone fetch") }
        harness.transport.onNamedFetch = { XCTFail("disabled named fetch") }
        let name = MessageID.random().text
        _ = try await mac.poll()
        let report = try await mac.messenger.fetchNamedMessages([name])
        XCTAssertEqual(report.outcomes[name], .failed)
        XCTAssertTrue(access.finishRecheck(access.beginRecheck(), account: "a") { true })
        XCTAssertNotEqual(try access.token(), disabled)
    }

    func testAuthenticationFailureOnlyRevokesItsOwnGeneration() throws {
        let access = DeviceUpgradeAccess()
        access.finishRecheck(access.beginRecheck(), account: "a") { true }
        let original = try access.permit()
        XCTAssertTrue(original.invalidateFailingAccount())
        XCTAssertThrowsError(try access.permit())
        access.finishRecheck(access.beginRecheck(), account: "a") { true }
        XCTAssertFalse(original.invalidateFailingAccount())
        XCTAssertTrue(try access.permit().isValid)
    }

    func testRemovalInvalidatesOnlyItsPairingAndSurvivesAccountRecovery() throws {
        let access = DeviceUpgradeAccess()
        let id = try XCTUnwrap(PairingID(rawValue: Data(repeating: 1, count: 16)))
        XCTAssertTrue(access.finishRecheck(access.beginRecheck(), account: "a") { true })
        let peer = try access.permit(for: id), unrelated = try access.permit()
        access.revoke(id)
        XCTAssertFalse(peer.isValid)
        XCTAssertTrue(unrelated.isValid)
        let notice = try peer.removalNotice(for: id)
        access.invalidateAccount()
        XCTAssertFalse(notice.isValid)
        XCTAssertTrue(access.finishRecheck(access.beginRecheck(), account: "a") { true })
        XCTAssertThrowsError(try access.permit(for: id))
    }

    /// Review round 3: a poll that finds traffic closed before its first fetch says so, and a stale
    /// caller permit while traffic is open is not reported as a closed gate.
    func testAPollStoppedBeforeItsFetchReportsAClosedGateOnly() async throws {
        let harness = DeviceHarness()
        let phone = try harness.makeDevice(.iOS)
        let access = phone.messenger.upgradeAccess
        access.setAvailable(false)
        let closed = try await phone.messenger.poll()
        XCTAssertTrue(closed.gateClosedBeforeFetch)
        access.setAvailable(true)
        let open = try await phone.messenger.poll()
        XCTAssertFalse(open.gateClosedBeforeFetch)
        let stale = try access.permit()
        access.setAvailable(false)
        access.setAvailable(true)
        let reopened = try await phone.messenger.poll(permit: stale)
        XCTAssertFalse(reopened.gateClosedBeforeFetch)
        XCTAssertTrue(reopened.outcomes.isEmpty)
    }
}
