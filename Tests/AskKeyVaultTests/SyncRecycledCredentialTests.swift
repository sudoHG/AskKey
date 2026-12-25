import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// Since when a credential is in the Recycle Bin of this Mac, and which Mac put it there. Synthetic values only.
final class SyncRecycledCredentialTests: SyncDecisionTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    /// Each credential in the bin as the read has it. Its days end exactly when the purge would delete it, so `purge` checks
    /// that it goes with that second and not with the one before.
    private func assertRecycled(_ library: SyncPermissionLibrary, _ id: String, since: Date, by mac: (DeviceID, String?)?,
                                _ message: String, line: UInt = #line) throws {
        let recycled = try XCTUnwrap(library.vault.syncRecycledCredentials().first { $0.credentialID == id }, message, line: line)
        XCTAssertEqual(recycled.since, Date(timeIntervalSince1970: since.timeIntervalSince1970.rounded(.down)), message, line: line)
        XCTAssertEqual(recycled.deletedBy, mac?.0, message, line: line)
        XCTAssertEqual(recycled.macName, mac?.1, message, line: line)
        func isDue(at cutoff: Date) throws -> Bool {
            let store = try library.store
            return try store.db.read { try store.recycledCredentialsDue($0, cutoff: sharedDateFormatter.string(from: cutoff)).contains { $0.id == id } }
        }
        XCTAssertTrue(try isDue(at: recycled.since), message, line: line)
        XCTAssertFalse(try isDue(at: recycled.since - 1), message, line: line)
    }

    func testWhenTheDaysBeganAndWhichMacDeletedIt() async throws {
        // The clock of a credential is kept to the second, and what applied is not.
        let clock = ManualDeviceClock(Date(timeIntervalSince1970: 1_800_000_000.6))
        let (library, macs) = try await makeMember(now: { clock.now() }), vault = library.vault, b = try macs.identity("B").deviceID
        try saveNames(library, macs)
        let own = try library.create("SYNTHETIC-OWN", .ask), (theirs, theirsID) = try remoteCredential(library, macs, "SYNTHETIC-THEIRS")
        let (binned, binnedID) = try remoteCredential(library, macs, "SYNTHETIC-BINNED", counter: 2)
        XCTAssertEqual(try vault.syncRecycledCredentials(), [])

        try advance(clock, library, by: day)
        let here = clock.now()
        try vault.deleteTextCredential(id: own, using: .allow)
        try advance(clock, library, by: day)
        let there = clock.now()
        // B deleted one for good, and put the other one into its bin long before that arrives here.
        XCTAssertEqual(try receive(library, macs, try macs.item("B", theirs.version.itemID, ["B": 5], content: nil), try macs.item(
            "B", binned.version.itemID, ["B": 6], content: Macs.credential("SYNTHETIC-BINNED", deletedAt: Date(timeIntervalSince1970: 1_700_000_000)))),
                       [.applied, .applied])
        try assertRecycled(library, own, since: here, by: nil, "deleted here")
        try assertRecycled(library, theirsID, since: there, by: (b, "B"), "deleted on B")
        try assertRecycled(library, binnedID, since: there, by: (b, "B"), "in B's Recycle Bin")
        XCTAssertEqual(try vault.syncRecycledCredentials().map(\.credentialID), [own, theirsID, binnedID].sorted())

        try advance(clock, library, by: day)
        try vault.restoreRecycledTextCredential(id: theirsID, using: .allow)
        XCTAssertFalse(try vault.syncRecycledCredentials().contains { $0.credentialID == theirsID })
        try advance(clock, library, by: day)
        let again = clock.now()
        try vault.deleteTextCredential(id: theirsID, using: .allow)
        try assertRecycled(library, theirsID, since: again, by: nil, "restored, and deleted here")

        // Without the names, and then without the event, the time stays.
        try breakRow(library, "sync_state", "key", "members")
        try assertRecycled(library, binnedID, since: there, by: (b, nil), "without the names")
        _ = try library.store.writeSyncTables { try $0.delete(.events) }
        try assertRecycled(library, binnedID, since: there, by: nil, "without its event")
        try assertRecycled(library, own, since: here, by: nil, "without its event")
        try end(library)
        try assertRecycled(library, binnedID, since: there, by: nil, "without a library")
    }

    /// The clock of one credential does not open: only that one is left out, since nothing says when its days began.
    func testADamagedClockHidesOnlyItsCredential() async throws {
        let (library, macs) = try await makeMember()
        let (one, oneID) = try remoteCredential(library, macs, "SYNTHETIC-ONE"), (two, twoID) = try remoteCredential(library, macs, "SYNTHETIC-TWO")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", one.version.itemID, ["B": 5], content: nil),
                                   try macs.item("B", two.version.itemID, ["B": 6], content: nil)), [.applied, .applied])
        try breakRow(library, "sync_recycle", "credential_id", oneID)
        XCTAssertEqual(try library.vault.syncRecycledCredentials().map(\.credentialID), [twoID])
    }
}
