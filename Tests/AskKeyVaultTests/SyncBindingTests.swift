import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyVault

/// The library binding's life (credential-sync spec → Local storage). Synthetic values only.
final class SyncBindingTests: SyncOutboundTestCase {
    func testOnlyAMembersBindingRecordsIntents() throws {
        let library = try makeLibrary(), store = try library.store
        func isBound() throws -> Bool { try store.readSyncTables { try $0.isBound() } }
        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic"), "no session")
        try library.vault.beginManagementSession(using: .allow)
        var ids = Set<Data>()
        for end in [SyncBindingPayload.State.left, .removed, .reset] {
            let binding = try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
            let id = try XCTUnwrap(binding.id)
            XCTAssertTrue(ids.insert(id).inserted, "the same library joined again is another binding")
            XCTAssertFalse(try isBound(), "not a member yet")
            XCTAssertThrowsError(try library.vault.beginSyncBinding(libraryID: .random(), userRecordName: "synthetic"), "one stands")
            XCTAssertEqual(try library.vault.syncApplyFailures(), [:], "a new binding has staged nothing yet")
            var settlement = SyncStageSettlement()
            settlement.failures = ["synthetic": 3]
            try library.vault.settleSyncStage(settlement, binding: id)
            XCTAssertEqual(try library.vault.syncApplyFailures(), ["synthetic": 3])
            try library.bind([])
            XCTAssertTrue(try isBound())
            XCTAssertEqual(try library.vault.syncBinding()?.id, id)
            try store.writeSyncTables { try $0.saveFreeze(.differs, capsRows: true) }
            try store.writeSyncTables { end == .reset ? try $0.deleteIdentityState() : try $0.endBinding(end) }
            XCTAssertEqual(try library.vault.syncBinding()?.state, end)
            XCTAssertNil(try library.vault.syncBinding()?.freeze, "nothing acts on it any more")
            XCTAssertNil(try library.vault.syncBinding()?.freezeCapsRows)
            XCTAssertFalse(try isBound())
            XCTAssertNil(try store.readSyncTables { try $0.boundLibraryID() })
            XCTAssertThrowsError(try library.bind([]), "an ended binding takes no credentials")
            XCTAssertThrowsError(try library.vault.stageSyncPage(.init(records: [], deletions: ["tip"]), binding: id)) {
                XCTAssertEqual($0 as? SyncStorageError, .bindingEnded)
            }
        }
    }

    /// Under these names and values an update finds the freeze and the choices that this version stored. Under any other, it
    /// would let content flow on a frozen Mac, or freeze it again at a fork that the person has decided.
    func testTheStoredFreezeAndTheChoicesKeepTheirNames() throws {
        let names: [(SyncFreezeReason, String)] = [(.fork, "fork"), (.differs, "differs"), (.ahead, "ahead"), (.unopened, "unopened")]
        for (reason, name) in names {
            var binding = SyncBindingPayload(libraryID: .random())
            (binding.freeze, binding.freezeCapsRows, binding.chosen) = (reason, true, [Data([1]), Data([2])])
            let plist: [String: Any] = ["libraryID": binding.libraryID, "freeze": name, "freezeCapsRows": true,
                                        "chosen": [Data([1]), Data([2])]]
            let written = try PropertyListSerialization.propertyList(from: binding.encoded(), format: nil)
            XCTAssertEqual(written as? NSDictionary, plist as NSDictionary)
            let stored = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            XCTAssertEqual(try SyncBindingPayload(encoded: stored), binding)
        }
        // The bytes of such a row, which this version and every later one must read. A plist keeps no order of its keys, so
        // what is written is compared by its content above.
        let row = "YnBsaXN0MDDUAQIDBAUICQpWY2hvc2VuVmZyZWV6ZV5mcmVlemVDYXBzUm93c1lsaWJyYXJ5SUSiBgdBAUECWHVub3BlbmVkCU8Q"
            + "EAABAgMEBQYHCAkKCwwNDg8IERgfLjg7PT9ISQAAAAAAAAEBAAAAAAAAAAsAAAAAAAAAAAAAAAAAAABc"
        var binding = try SyncBindingPayload(libraryID: XCTUnwrap(SyncID(rawValue: Data(0..<16))))
        (binding.freeze, binding.freezeCapsRows, binding.chosen) = (.unopened, true, [Data([1]), Data([2])])
        XCTAssertEqual(try SyncBindingPayload(encoded: XCTUnwrap(Data(base64Encoded: row))), binding)
    }

    /// A join and a library that stands are nobody's founding to give up.
    func testOnlyAFoundingIsGivenUp() throws {
        let library = try makeLibrary(), vault = library.vault
        let id = try XCTUnwrap(vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic").id)
        var settlement = SyncStageSettlement()
        settlement.failures = ["synthetic": 3]
        try vault.settleSyncStage(settlement, binding: id)
        for isMember in [false, true] {
            if isMember { try library.bind([]) }
            let binding = try vault.syncBinding()
            XCTAssertEqual(binding?.isMember, isMember)
            XCTAssertFalse(try vault.endSyncFounding(id))
            XCTAssertEqual(try vault.syncBinding(), binding)
            XCTAssertEqual(try vault.syncApplyFailures(), ["synthetic": 3])
        }
    }

    private func founder() throws -> SyncStatement.Member {
        let card = try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .macOS, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        return .init(card: card, headID: .random(), displayName: "Studio Mac")
    }

    /// The library is gone from iCloud. A founding or a join takes the place of its binding, if that is the one that the caller
    /// means, and in one transaction with it. The counter mark goes only if it does not open.
    func testTheNextBindingTakesThePlaceOfOneWhoseLibraryIsGone() throws {
        let library = try makeLibrary(), vault = library.vault, store = try library.store, account = "synthetic"
        let next = SyncID.random(), founder = try founder()
        let begins: [(Data?) throws -> SyncBindingPayload] = [
            { try vault.beginSyncBinding(libraryID: next, userRecordName: account, replacing: $0) },
            { try vault.beginSyncFounding(libraryID: next, as: founder, allowRemote: true, userRecordName: account, replacing: $0) },
        ]
        let mark = SyncWriterMark(deviceID: try XCTUnwrap(DeviceID(rawValue: Data(count: 16))), mark: 7)
        try vault.saveSyncWriterMark(mark)
        for (isFounding, begin) in zip([false, true], begins) {
            let old = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: account)
            XCTAssertThrowsError(try begin(old.id), "a join is ended by its own flow")
            try library.bind([])
            try vault.saveSyncAllowRemote(false, libraryID: library.libraryID)
            var settlement = SyncStageSettlement()
            settlement.failures = ["synthetic": 3]
            try vault.settleSyncStage(settlement, binding: XCTUnwrap(old.id))
            try store.writeSyncTables { try $0.saveFreeze(.differs, capsRows: true) }
            let stands = try vault.syncBinding()
            for other in [nil, Data(count: 16)] { XCTAssertThrowsError(try begin(other)) }
            XCTAssertEqual(try vault.syncBinding(), stands)
            XCTAssertEqual(try vault.syncAllowRemote(libraryID: library.libraryID), .off, "its answer stays too")
            let binding = try begin(old.id)
            XCTAssertEqual(binding.libraryID, next.rawValue)
            XCTAssertEqual(binding.state, .joining)
            XCTAssertNotEqual(binding.id, old.id)
            XCTAssertNil(binding.freeze)
            XCTAssertEqual(binding.founder != nil, isFounding)
            XCTAssertEqual(try vault.syncBinding(), binding)
            XCTAssertEqual(try vault.syncApplyFailures(), [:], "what was read of the old library is gone")
            XCTAssertThrowsError(try vault.stageSyncPage(.init(records: [], deletions: ["tip"]), binding: XCTUnwrap(old.id)))
            XCTAssertEqual(try vault.syncWriterMark(), mark)
            try store.writeSyncTables { try $0.endBinding(.left) }
        }
        _ = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: account)
        try library.bind([])
        library.library.keys.deviceItems[.syncWriterMark] = Data([0])
        XCTAssertThrowsError(try vault.syncWriterMark())
        _ = try begins[0](vault.syncBinding()?.id)
        XCTAssertNil(try vault.syncWriterMark())
    }

    /// This Mac has deleted its library, so nobody is asked again. Only that library's binding ends.
    func testTheBindingOfADeletedLibrary() throws {
        let library = try makeLibrary(), vault = library.vault
        let id = try XCTUnwrap(vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic").id)
        try library.bind([])
        vault.endManagementSession()
        try vault.endDeletedSyncLibrary(Data(count: 16))
        XCTAssertEqual(try vault.syncBinding()?.isMember, true)
        try vault.endDeletedSyncLibrary(id)
        XCTAssertEqual(try vault.syncBinding()?.state, .left)
        try library.store.writeSyncTables { try $0.setState(.binding, Data("synthetic".utf8)) }
        try vault.endDeletedSyncLibrary(id)
        XCTAssertNotNil(try library.store.readSyncTables { try $0.state(.binding) }, "another one, by all that is known")
    }

    /// Under any other names, an update would find a founding that nobody can carry on or give up.
    func testTheStoredFounderKeepsItsNames() throws {
        let card = Data([1, 2]), head = SyncID.random(), library = SyncID.random()
        let plist: [String: Any] = ["libraryID": library.rawValue, "offersRecoveryKey": true,
                                    "founder": ["card": card, "headID": head.rawValue, "displayName": "Synthetic Mac"]]
        let stored = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let binding = try SyncBindingPayload(encoded: stored)
        XCTAssertNotNil(binding.founder)
        XCTAssertEqual(binding.offersRecoveryKey, true)
        let written = try PropertyListSerialization.propertyList(from: binding.encoded(), format: nil)
        XCTAssertEqual(written as? NSDictionary, plist as NSDictionary)
    }

    /// Under any other names, an update would say again what the person dismissed.
    func testWhatWasDismissedKeepsItsNames() throws {
        var binding = SyncBindingPayload(libraryID: .random())
        (binding.dismissed, binding.isEndDismissed, binding.restoredAt, binding.lateCancels) = ([Data([1])], true, 7, [Data([2])])
        let plist: [String: Any] = ["libraryID": binding.libraryID, "dismissed": [Data([1])], "isEndDismissed": true, "restoredAt": 7,
                                    "lateCancels": [Data([2])]]
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: binding.encoded(), format: nil) as? NSDictionary, plist as NSDictionary)
        XCTAssertEqual(try SyncBindingPayload(encoded: PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)), binding)
    }

    func testABindingThisReaderCannotReadKeepsCaptureOnAndTheSettingOff() throws {
        let library = try makeLibrary(), store = try library.store
        try store.writeSyncTables { try $0.setState(.binding, Data("synthetic".utf8)) }
        XCTAssertTrue(try store.readSyncTables { try $0.isBound() })
        XCTAssertNil(try store.readSyncTables { try $0.boundLibraryID() })
        try library.vault.beginManagementSession(using: .allow)
        XCTAssertThrowsError(try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic"))
        try store.writeSyncTables { try $0.endBinding(.reset) }
        XCTAssertFalse(try store.readSyncTables { try $0.isBound() }, "a reset clears it")
        // The first payload, without the later fields, is a member's.
        try store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: library.libraryID).encoded()) }
        XCTAssertEqual(try store.readSyncTables { try $0.boundLibraryID() }, library.libraryID)
    }
}
