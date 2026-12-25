import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The Apple Account has changed since B founded or joined, so nobody can ask the old one's CloudKit what became of it. It
/// ends on this Mac when the person begins another one.
extension SyncEnrollmentJoinTests {
    private static let other = "synthetic-other"

    private func changeAccount() async throws {
        b.mac.backend.accountState = .available(userRecordName: Self.other)
        await b.devices.accountMayHaveChanged()
        XCTAssertEqual(b.sync.accountProblem(Mac.account), .accountChanged)
    }

    /// A cancelled join, whether or not its Add got through. A join that nobody has cancelled stays.
    func testACancelledJoinOfAnotherAccount() async throws {
        for isAdded in [false, true] {
            try await beginWaiting()
            try await cancel()
            try await rest()
            if isAdded { try await add() }
            try await changeAccount()
            let scans = scans
            try await join.settleCancelledJoin()
            try await assertItEnded(nil, "added: \(isAdded)")
            XCTAssertEqual(self.scans, scans)
            let founding = try b.sync.newFounding(named: "B")
            let grant = try await b.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
            try await b.sync.found(founding, allowRemote: true, approvedBy: grant)
            XCTAssertEqual(try b.mac.vault.syncBinding()?.userRecordName, Self.other)
        }
        try await beginWaiting()
        try await changeAccount()
        try await join.settleCancelledJoin()
        XCTAssertNotNil(try stored)
    }

    /// Adding a Mac settles it as well, and goes on in the new account.
    func testAddingAMacAfterACancelledJoinOfAnotherAccount() async throws {
        try await beginWaiting()
        try await cancel()
        try await rest()
        try await changeAccount()
        let scans = scans, enrollment = try XCTUnwrap(b.devices.enrollment)
        await enrollment.start()
        XCTAssertEqual(enrollment.state, .pairing)
        XCTAssertNil(try b.mac.vault.syncBinding())
        XCTAssertEqual(self.scans, scans)
        await enrollment.pairing?.cancel()
    }

    /// An unfinished founding keeps B from joining while its account is signed in.
    func testAFoundingOfAnotherAccount() async throws {
        try await start()
        let library = SyncID(rawValue: Data(repeating: 9, count: 16))!
        try b.sync.begin(SyncFounding(libraryID: library, founder: b.mac.member, userRecordName: Mac.account), allowRemote: true)
        do {
            try await pairAgain()
            XCTFail("it began over a founding")
        } catch { XCTAssertEqual(error as? SyncEnrollmentRefusal, .unfinished) }
        XCTAssertNotNil(try b.mac.vault.unfinishedSyncFounding())
        try await changeAccount()
        try await pairAgain()
        XCTAssertNil(try b.mac.vault.syncBinding())
        try await confirm()
        XCTAssertEqual(try stored?.userRecordName, Self.other)
    }
}
