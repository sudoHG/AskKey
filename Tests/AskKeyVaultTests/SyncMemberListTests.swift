import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// How the member list takes what a pass has read (credential-sync spec → Local storage). What a pass reads is tested with
/// the coordinator (`SyncFreezeTests+Members.swift`). Synthetic values only.
final class SyncMemberListTests: SyncConflictTestCase {
    private func entry(_ name: String, of library: SyncID, at position: UInt32, departure: SyncMemberList.Entry.Departure? = nil,
                       isOnPath: Bool = true) throws -> SyncMemberList.Entry {
        SyncMemberList.Entry(library: library, admission: Macs.digest(name), device: try XCTUnwrap(DeviceID(rawValue: Macs.id(name).rawValue)),
                             name: name, admittedAt: Date(timeIntervalSince1970: 1_800_000_000), position: position,
                             signer: position == 0 ? nil : Macs.digest("signer"), departure: departure, isOnPath: isOnPath)
    }

    func testAPassMovesOnlyTheEntriesOfItsLibrary() throws {
        let library = try makeLibrary(), one = Macs.id("a library"), two = Macs.id("b library")
        func save(_ entries: [SyncMemberList.Entry], of id: SyncID) throws {
            try library.store.writeSyncTables { try $0.saveMembers(entries, of: id) }
        }
        let first = try entry("first", of: one, at: 0), second = try entry("second", of: one, at: 3, departure: .left)
        let removed = try entry("removed", of: one, at: 5, departure: .removed(by: Macs.digest("first")), isOnPath: false)
        try save([removed, second, first], of: one)
        XCTAssertEqual(try library.vault.syncMemberList().entries, [first, second, removed], "as stored, in the order of the chain")

        let other = try entry("other", of: two, at: 0), gone = try entry("gone", of: two, at: 1)
        try save([other, gone], of: two)
        try save([other], of: two)
        let kept = try entry("gone", of: two, at: 1, isOnPath: false)
        let list = try library.vault.syncMemberList()
        XCTAssertEqual(Set(list.entries.map(\.name)), ["first", "second", "removed", "other", "gone"])
        XCTAssertEqual(list.entries.filter { $0.library == one }, [first, second, removed])
        XCTAssertEqual(list.entries.filter { $0.library == two }, [other, kept])

        // A pass that has not read every statement brings none, which changes nothing.
        try save([], of: two)
        XCTAssertEqual(try library.vault.syncMemberList(), list)
        XCTAssertNil(list.name(of: Macs.digest("unknown")))
    }
}
