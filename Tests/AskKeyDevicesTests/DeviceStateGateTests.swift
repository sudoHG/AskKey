import AskKeyDevices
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
}
