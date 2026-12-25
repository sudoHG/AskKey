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

    /// What a library's entries do not say of its chain goes with them, and nothing of another library's does.
    func testAPassReplacesOnlyWhatItSaysOfItsOwnChain() throws {
        let library = try makeLibrary(), one = Macs.id("a library"), two = Macs.id("b library")
        let first = try entry("first", of: one, at: 0), other = try entry("other", of: two, at: 0)
        func chain(_ tip: UInt32, _ change: UInt32? = nil, astray: Set<SyncDigest> = []) -> SyncMemberList.Chain {
            .init(tip: tip, recoveryKeyChange: change.map { .init(statement: Macs.digest("change"), signer: first.admission, position: $0) },
                  astray: astray)
        }
        func save(_ entries: [SyncMemberList.Entry], _ chain: SyncMemberList.Chain?, of id: SyncID) throws {
            try library.store.writeSyncTables { try $0.saveMembers(entries, chain: chain, of: id) }
        }
        try save([first], chain(4, 3, astray: [Macs.digest("x"), Macs.digest("y")]), of: one)
        try save([other], chain(0), of: two)
        XCTAssertEqual(try library.vault.syncMemberList().chains,
                       [one: chain(4, 3, astray: [Macs.digest("x"), Macs.digest("y")]), two: chain(0)])
        try save([first], chain(5), of: one)
        try save([], nil, of: two)
        XCTAssertEqual(try library.vault.syncMemberList(), SyncMemberList([first, other], chains: [one: chain(5), two: chain(0)]))
    }

    /// The row outlives every binding, so under any other names an update would lose the Macs in it.
    func testTheStoredListKeepsItsNames() throws {
        let library = try makeLibrary(), one = Macs.id("a library"), first = try entry("first", of: one, at: 0)
        let removed = try entry("removed", of: one, at: 5, departure: .removed(by: first.admission), isOnPath: false)
        let signer = Macs.digest("signer"), change = Macs.digest("change"), time = Date(timeIntervalSince1970: 1_800_000_000)
        func bytes(_ digest: SyncDigest) -> Data { digest.rawValue }
        let plist: [String: Any] = [
            "entries": [["library": one.rawValue, "admission": bytes(first.admission), "device": first.device.rawValue, "name": "first",
                         "admittedAt": time, "position": 0, "departed": false, "isOnPath": true] as [String: Any],
                        ["library": one.rawValue, "admission": bytes(removed.admission), "device": removed.device.rawValue, "name": "removed",
                         "admittedAt": time, "position": 5, "signer": bytes(signer), "departed": true, "removedBy": bytes(first.admission),
                         "isOnPath": false] as [String: Any]],
            "chains": [["library": one.rawValue, "tip": 7, "astray": [bytes(removed.admission)],
                        "recoveryKeyChange": ["statement": bytes(change), "signer": bytes(first.admission), "position": 6] as [String: Any]] as [String: Any]],
        ]
        let list = SyncMemberList([first, removed], chains: [one: .init(
            tip: 7, recoveryKeyChange: .init(statement: change, signer: first.admission, position: 6), astray: [removed.admission])])
        try library.store.writeSyncTables { tables in
            try tables.saveMembers(list.entries, chain: list.chains[one], of: one)
            let row = try XCTUnwrap(tables.state(.members))
            XCTAssertEqual(try PropertyListSerialization.propertyList(from: row, format: nil) as? NSDictionary, plist as NSDictionary)
            try tables.setState(.members, PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0))
        }
        XCTAssertEqual(try library.vault.syncMemberList(), list)
    }

    /// A row from before this Mac kept anything of the chain still has its entries.
    func testARowWithoutChainsStillReads() throws {
        let library = try makeLibrary(), one = Macs.id("a library"), first = try entry("first", of: one, at: 0)
        try library.store.writeSyncTables { tables in
            try tables.saveMembers([first], chain: .init(tip: 4, recoveryKeyChange: nil, astray: []), of: one)
            let row = try XCTUnwrap(tables.state(.members))
            var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: row, format: nil) as? [String: Any])
            XCTAssertNotNil(plist.removeValue(forKey: "chains"))
            try tables.setState(.members, PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0))
        }
        XCTAssertEqual(try library.vault.syncMemberList(), SyncMemberList([first]))
    }
}
