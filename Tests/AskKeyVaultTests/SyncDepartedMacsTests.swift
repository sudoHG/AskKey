import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Which admission of a Mac is its newest (credential-sync spec → Removal → Credentials to Change). What the list then shows is
/// tested with the coordinator (`SyncComingBackTests`). Synthetic values only.
final class SyncDepartedMacsTests: XCTestCase {
    private typealias Entry = SyncMemberList.Entry
    private let earlier = SyncApplyMacs.id("a library"), later = SyncApplyMacs.id("b library")

    /// Named `B1` and the like: the Mac, and which admission of its own.
    private func entry(_ name: String, in library: SyncID, at position: UInt32, day: TimeInterval, _ departure: Entry.Departure? = nil,
                       isOnPath: Bool = true) throws -> Entry {
        Entry(library: library, admission: SyncApplyMacs.digest(name), device: try XCTUnwrap(DeviceID(rawValue: SyncApplyMacs.id(String(name.prefix(1))).rawValue)),
              name: name, admittedAt: Date(timeIntervalSince1970: 1_800_000_000 + day * 86_400), position: position,
              signer: nil, departure: departure, isOnPath: isOnPath)
    }

    private func assertOrder(_ names: [String], isBack: Bool, _ entries: [Entry], library: SyncID?, line: UInt = #line) {
        let macs = SyncDepartedMacs(SyncMemberList(entries), library: library)
        XCTAssertEqual(macs.after(SyncApplyMacs.digest(names[0])), names.dropFirst().map(SyncApplyMacs.digest), line: line)
        for name in names { XCTAssertEqual(macs.isBack(SyncApplyMacs.digest(name)), isBack, name, line: line) }
    }

    func testTheNewestAdmission() throws {
        let first = try entry("B1", in: earlier, at: 1, day: 1, .left), second = try entry("B2", in: earlier, at: 5, day: 2)
        let other = try entry("C1", in: earlier, at: 9, day: 3)
        assertOrder(["B1", "B2"], isBack: true, [second, other, first], library: earlier)
        assertOrder(["B1", "B2"], isBack: true, [second, other, first], library: nil)
        // It was removed again, or its last Add is only on a branch that this Mac does not follow.
        var again = second
        again.departure = .removed(by: other.admission)
        assertOrder(["B1", "B2"], isBack: false, [first, again, other], library: earlier)
        again = second
        again.isOnPath = false
        assertOrder(["B2", "B1"], isBack: false, [first, again, other], library: earlier)
        // Both are only there.
        var alsoThere = first
        alsoThere.isOnPath = false
        assertOrder(["B1", "B2"], isBack: false, [alsoThere, again, other], library: earlier)
    }

    /// Nobody told this Mac what became of a member of a library that it left. The library it is in counts, or else the one that
    /// admitted a Mac last, whatever the library's ID.
    func testAnotherLibrary() throws {
        for (old, new) in [(earlier, later), (later, earlier)] {
            let first = try entry("B1", in: old, at: 7, day: 1), left = try entry("B2", in: new, at: 1, day: 5, .left)
            for library in [new, nil] { assertOrder(["B1", "B2"], isBack: false, [first, left], library: library) }
            // A clock that was wrong in the old one.
            let ahead = try entry("B1", in: old, at: 7, day: 900)
            assertOrder(["B1", "B2"], isBack: false, [ahead, left], library: new)
            var back = left
            back.departure = nil
            var gone = first
            gone.departure = .left
            assertOrder(["B1", "B2"], isBack: true, [gone, back], library: new)
        }
    }

    func testAMacThatTheListDoesNotKnow() throws {
        let macs = SyncDepartedMacs(SyncMemberList([try entry("B1", in: earlier, at: 1, day: 1), try entry("B2", in: later, at: 1, day: 1),
                                                    try entry("C1", in: later, at: 2, day: 1)]), library: later)
        let unknown = SyncApplyMacs.digest("unknown"), known = SyncApplyMacs.digest("B1")
        XCTAssertFalse(macs.isBack(unknown))
        XCTAssertEqual(macs.after(unknown), [])
        XCTAssertNil(macs.areOfOneMac(unknown, known))
        XCTAssertNil(macs.areOfOneMac(known, unknown))
        XCTAssertEqual(macs.areOfOneMac(known, SyncApplyMacs.digest("B2")), true)
        XCTAssertEqual(macs.areOfOneMac(known, SyncApplyMacs.digest("C1")), false)
    }
}
