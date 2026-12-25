import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The send queue as the coordinator reads it, and what it writes back (credential-sync spec → Sending). A member library
/// ("Here") with A and B. Synthetic values only.
final class SyncOutboundQueueTests: SyncConflictTestCase {
    private func queue(_ library: SyncPermissionLibrary, _ macs: Macs, under epoch: UInt32 = 1) throws -> [SyncQueuedSend] {
        try library.vault.syncSendQueue(as: try XCTUnwrap(macs.admissions["Here"]), under: epoch)
    }

    private func status(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> SyncOutboundStatus {
        try library.vault.syncOutboundStatus(writer: here(macs))
    }

    private func setAside(_ library: SyncPermissionLibrary, _ itemID: SyncID, ignored: Bool = false, fields: Data? = Data([1])) throws {
        try library.store.writeSyncTables {
            try $0.saveSetAside(SyncSetAsideRecord(recordName: SyncRecordName.item(itemID).text, systemFields: fields, ignored: ignored))
        }
    }

    /// Damages the item's rows of the queue on disk, so that they no longer open.
    private func damage(_ library: SyncPermissionLibrary, _ itemID: SyncID) throws {
        try library.store.db.write {
            try $0.execute(sql: #"UPDATE "sync_outbound" SET "sealed" = x'00' WHERE "record_name" = ?"#, arguments: [SyncRecordName.item(itemID).text])
        }
    }

    // MARK: Order and target

    /// What tells the other Macs of a stricter permission, a shorter expiry, a recycling or a deletion goes first. A version
    /// that does none of it, and a cleanup, do not.
    func testWhatRestrictsGoesFirst() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        let soon = Date(timeIntervalSince1970: 1_900_000_000), later = soon + 1_000
        var ids: [String: String] = [:]
        for (name, expiry) in ["looser": nil, "stricter": nil, "shorter": later, "longer": soon, "recycled": nil, "gone": nil,
                               "edited": nil] as [String: Date?] {
            ids[name] = try remoteCredential(library, macs, name, permission: name == "looser" ? .hidden : .allowed, expiresAt: expiry).id
        }
        func save(_ name: String, _ permission: CredentialPermission = .allowed, value: String = "synthetic-value", expiresAt: Date? = nil) throws {
            _ = try vault.updateTextCredential(id: ids[name]!, .init(name: name, value: value, permission: permission, expiresAt: expiresAt),
                                               using: .allow)
        }
        try save("looser", .allowed)
        try save("stricter", .ask)
        try save("shorter", expiresAt: soon)
        try save("longer", expiresAt: later)
        try save("edited", value: "synthetic-second")
        for name in ["recycled", "gone"] { try vault.deleteTextCredential(id: ids[name]!, using: .allow) }
        try vault.permanentlyDeleteRecycledTextCredential(id: ids["gone"]!, using: .allow)
        try library.create("SYNTHETIC-NEW", .hidden)
        try build(library, macs)
        let sends = try queue(library, macs), first = Set(["stricter", "shorter", "recycled", "gone"].map(Macs.id))
        XCTAssertEqual(sends.count, 8)
        XCTAssertEqual(Set(sends.filter(\.restricts).map(\.itemID)), first)
        XCTAssertEqual(Set(sends.prefix(4).map(\.itemID)), first)
        XCTAssertFalse(sends.contains(where: \.restrictionOnly))
        for sorted in [sends.prefix(4), sends.dropFirst(4)] {
            XCTAssertEqual(sorted.map(\.byteCount), sorted.map(\.byteCount).sorted())
        }

        // The branch of a conflict restricts when this Mac's side does, and the cleanup of one never does.
        try confirm(library, try vault.syncBuiltVersions().map { try $0.version() })
        let (_, _, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        try build(library, macs)
        XCTAssertEqual(try queue(library, macs).map(\.restricts), [false])
        try confirm(library, try vault.syncBuiltVersions().map { try $0.version() })
        try resolve(library, try conflict(library), .keepThisMacs)
        for _ in 0..<2 {
            try build(library, macs)
            XCTAssertEqual(try queue(library, macs).map(\.restricts), [false])
            try confirm(library, try vault.syncBuiltVersions().map { try $0.version() })
        }
        XCTAssertEqual(try vault.syncConflicts(), [], id)

        let (remote, hidden) = try remoteCredential(library, macs, "SYNTHETIC-HIDDEN", permission: .allowed)
        _ = try vault.updateTextCredential(id: hidden, .init(name: "SYNTHETIC-HIDDEN", value: "synthetic-local", permission: .hidden), using: .allow)
        let other = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential("SYNTHETIC-HIDDEN", value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, other), [.conflict])
        let branch = try XCTUnwrap(build(library, macs).first { $0.originID == remote.version.itemID })
        XCTAssertEqual(try queue(library, macs).first { $0.itemID == branch.itemID }?.restricts, true)
    }

    /// The size is that of the sealed record, so what the queue calls an asset is one.
    func testTheSizeIsThatOfTheSealedRecord() async throws {
        let (library, macs) = try await makeMember()
        for count in [1, 5_000, 400_000, 1_100_000] {
            _ = try library.vault.createTextCredential(.init(name: "SYNTHETIC-\(count)", value: String(repeating: "x", count: count)), using: .allow)
        }
        try build(library, macs)
        let key = SyncKeys.contentKey(epochKey: .init(size: .bits256), libraryID: library.libraryID, epoch: 1)
        for send in try queue(library, macs) {
            let version = try XCTUnwrap(library.vault.syncBuiltVersion(itemID: send.itemID, digest: send.digest))
            XCTAssertEqual(try version.sealed(contentKey: key, wrapEpoch: 1).count, send.byteCount)
        }
        XCTAssertEqual(try queue(library, macs).filter(\.usesAsset).count, 1)
    }

    /// A save replaces the record that the version covers, and the same version only under a newer wrap epoch. Anything else
    /// is read first.
    func testWhatASaveReplaces() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-ONE")
        let item = remote.version.itemID, fields = Data("synthetic fields".utf8)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-ONE", value: "synthetic-second"), using: .allow)
        let built = try XCTUnwrap(build(library, macs).first)
        func onServer(_ version: SyncItemVersion?, epoch: UInt32 = 1) throws {
            try library.store.writeSyncTables { tables in
                var record = try XCTUnwrap(tables.itemRecord(item))
                record.payload.server = version.flatMap { SyncServerRecord(.init(version: $0, wrapEpoch: epoch, systemFields: fields)) }
                try tables.save(record)
            }
        }
        func target(under epoch: UInt32 = 1) throws -> SyncSendTarget? { try queue(library, macs, under: epoch).first?.target }
        let concurrent = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-ONE")).version
        try onServer(nil)
        XCTAssertEqual(try target(), .new)
        try onServer(remote.version)
        XCTAssertEqual(try target(), .replacing(systemFields: fields))
        try onServer(concurrent)
        XCTAssertEqual(try target(), .unread)
        try onServer(built)
        XCTAssertEqual(try target(), .unread)
        XCTAssertEqual(try target(under: 2), .replacing(systemFields: fields))
        try onServer(built, epoch: 2)
        XCTAssertEqual(try target(under: 2), .unread, "a record is never wrapped back")

        // An ignored marker is replaced as it is, whatever the row says.
        try onServer(concurrent)
        try setAside(library, item)
        XCTAssertEqual(try queue(library, macs), [])
        try setAside(library, item, ignored: true, fields: Data([7]))
        XCTAssertEqual(try target(), .replacing(systemFields: Data([7])))
        try setAside(library, item, ignored: true, fields: nil)
        XCTAssertEqual(try target(), .unread)
        try library.vault.forgetSyncServerRecord(itemID: item)
        XCTAssertEqual(try target(), .new)
        XCTAssertEqual(try library.vault.syncSetAsideRecords(), [])
    }

    // MARK: Whose version

    /// After a Start Over or a join, what the earlier library left in the queue is neither built nor sent nor counted. The
    /// credential's next change is this library's.
    func testWhatAnotherLibraryLeftStaysHere() async throws {
        let (library, macs) = try await makeMember(), store = try library.store
        let built = try library.create("SYNTHETIC-BUILT", .ask)
        try build(library, macs)
        try library.create("SYNTHETIC-PENDING", .ask)
        let (remote, applied) = try remoteCredential(library, macs, "SYNTHETIC-APPLIED")
        _ = try library.vault.updateCredentialPermission(id: applied, permission: .hidden, using: .allow)
        XCTAssertEqual(try status(library, macs).waiting.count, 3)

        let next = SyncID.random()
        try store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: next).encoded()) }
        XCTAssertEqual(try queue(library, macs), [])
        XCTAssertEqual(try build(library, macs, libraryID: next), [])
        XCTAssertEqual(try library.vault.syncSendsDue(), [])
        XCTAssertEqual(try intents(library), [])
        let empty = try status(library, macs)
        XCTAssertEqual(empty, SyncOutboundStatus())
        XCTAssertTrue(try store.readSyncTables { try $0.isLeftOver(XCTUnwrap($0.itemRecord(remote.version.itemID))) })

        _ = try library.vault.updateTextCredential(id: built, .init(name: "SYNTHETIC-BUILT", value: "synthetic-second"), using: .allow)
        XCTAssertEqual(try intents(library).map(\.credentialID), [built])
        XCTAssertEqual(try status(library, macs).waiting.count, 1)

        // Without a stamp, as a row stored before there was one, it counts as the bound library's.
        try store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: library.libraryID).encoded()) }
        XCTAssertEqual(try queue(library, macs).count, 1)
        try store.writeSyncTables { tables in
            for row in try tables.rows(.outbound) {
                var payload = try SyncOutboundPayload(encoded: row.payload)
                payload.library = nil
                try tables.save(.outbound, [row.columns[0], row.columns[1]], payload: try payload.encoded())
            }
        }
        XCTAssertEqual(try queue(library, macs).count, 1)
    }

    /// What this library starts with is not sent into it again, but the next change of it is this library's.
    func testTheNextChangeAfterAnotherLibraryIsBuilt() async throws {
        let (library, macs) = try await makeMember(), next = SyncID.random()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-ONE")
        _ = try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try library.store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: next).encoded()) }
        XCTAssertEqual(try build(library, macs, libraryID: next), [])
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-ONE", value: "synthetic-second", permission: .hidden), using: .allow)
        let version = try XCTUnwrap(build(library, macs, libraryID: next).first)
        XCTAssertEqual(version.itemID, remote.version.itemID)
        XCTAssertEqual(version.libraryID, next)
    }

    /// No other Mac takes a version of an admission of this Mac's that has ended.
    func testAnotherAdmissionsVersionIsNotOffered() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-ONE", .ask)
        try build(library, macs)
        XCTAssertEqual(try queue(library, macs).count, 1)
        XCTAssertEqual(try library.vault.syncSendQueue(as: Macs.digest("synthetic later admission"), under: 1), [])
    }

    // MARK: The handover

    /// The values of a version count as published before the transport has it: for a departure that is recorded already, and
    /// for one that comes later, also when CloudKit never answered. A version that no send has carried counts for none.
    func testAVersionCountsAsPublishedFromTheHandover() async throws {
        for departsFirst in [true, false] {
            let (library, macs) = try await makeMember()
            try library.create("SYNTHETIC-SENT", .ask)
            try library.create("SYNTHETIC-UNSENT", .ask)
            try build(library, macs)
            let sends = try queue(library, macs), sent = try XCTUnwrap(sends.first)
            try await macs.remove("B", by: "A")
            func names() throws -> [String] { try library.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name) }
            if departsFirst {
                try library.vault.recordSyncExposures(try macs.state.exposures)
                XCTAssertEqual(try names(), [])
            }
            XCTAssertEqual(try library.vault.handOverSyncVersions([sent], under: 1, at: Date()), [sent.itemID])
            if !departsFirst { try library.vault.recordSyncExposures(try macs.state.exposures) }
            let credential = try XCTUnwrap(record(library, sent.itemID)?.credentialID)
            XCTAssertEqual(try library.vault.syncCredentialsToChange().flatMap(\.entries).map(\.credentialID), [credential])
            // Once more, for a second try, changes nothing.
            XCTAssertEqual(try library.vault.handOverSyncVersions([sent], under: 1, at: Date()), [sent.itemID])
            XCTAssertEqual(try names().count, 1)
        }
    }

    /// What has changed since the batch was chosen is not handed over, and its values are not published.
    func testWhatIsNoLongerWantedIsNotHandedOver() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        try await macs.remove("B", by: "A")
        try vault.recordSyncExposures(try macs.state.exposures)
        for name in ["kept", "aside", "gone", "fails", "staged", "damaged"] { try library.create("SYNTHETIC-\(name)", .ask) }
        let built = try build(library, macs), sends = try queue(library, macs)
        XCTAssertEqual(sends.count, 6)
        func item(_ name: String) throws -> SyncID {
            try XCTUnwrap(built.first { try object($0.content).name == "SYNTHETIC-\(name)" }).itemID
        }
        try setAside(library, try item("aside"))
        let gone = try item("gone"), damaged = try item("damaged")
        try library.store.writeSyncTables { try $0.deleteOutbound(sequence: XCTUnwrap($0.builtVersion(gone)).sequence) }
        let staged = SyncRecordName.item(try item("staged")).text, fails = SyncRecordName.item(try item("fails")).text
        try library.store.writeSyncTables {
            try $0.append(.inbound, [staged], payload: Data([1]))
            try $0.setState(.failing, try PropertyListEncoder().encode([fails: 1]))
        }
        try damage(library, damaged)
        XCTAssertEqual(try vault.handOverSyncVersions(sends, under: 1, at: Date()), [try item("kept")])
        XCTAssertEqual(try vault.syncCredentialsToChange().flatMap(\.entries).map(\.name), ["SYNTHETIC-kept"])
        XCTAssertEqual(try queue(library, macs).map(\.itemID), [try item("kept")])
        XCTAssertNil(try vault.syncBuiltVersion(itemID: gone, digest: try XCTUnwrap(sends.first { $0.itemID == gone }).digest))
        let status = try status(library, macs)
        XCTAssertEqual([status.unreadableCount, status.waiting.count], [1, 4])
    }

    // MARK: Refused, and the status

    func testTheStatusNamesWhatGoesNowhere() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        let large = try vault.createTextCredential(.init(name: "SYNTHETIC-WAITS", value: "synthetic-value"), using: .allow).id
        let refused = try library.create("SYNTHETIC-REFUSED", .ask), aside = try library.create("SYNTHETIC-ASIDE", .ask)
        let sent = try build(library, macs)
        let send = try XCTUnwrap(queue(library, macs).first { try record(library, $0.itemID)?.credentialID == refused })
        try vault.refuseSyncVersion(itemID: send.itemID, digest: Macs.digest("another version"))
        XCTAssertEqual(try queue(library, macs).count, 3)
        try vault.refuseSyncVersion(itemID: send.itemID, digest: send.digest)
        XCTAssertEqual(try queue(library, macs).count, 2)
        XCTAssertEqual(try vault.syncSendsDue().count, 2)
        try setAside(library, try XCTUnwrap(sent.first { try record(library, $0.itemID)?.credentialID == aside }).itemID)
        var found = try status(library, macs)
        XCTAssertEqual(found.notSynced, [refused: .refused, aside: .awaitsDecision])
        XCTAssertEqual([found.waiting.count, found.confirmedCount, found.itemCount, found.unreadableCount], [3, 0, 3, 0])

        // An open conflict waits for the person, and so does what is on its branch.
        let (_, _, conflicted) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        let branch = try XCTUnwrap(build(library, macs).first { $0.originID != nil })
        XCTAssertNil(try status(library, macs).notSynced[conflicted])
        try vault.updateCredentialPermission(id: conflicted, permission: .hidden, using: .allow)
        found = try status(library, macs)
        XCTAssertEqual(found.notSynced[conflicted], .awaitsDecision)
        XCTAssertNil(found.notSynced[large])
        // Of two reasons, the one that no decision ends is said, whichever row comes first.
        try vault.refuseSyncVersion(itemID: branch.itemID, digest: branch.digest)
        XCTAssertEqual(try status(library, macs).notSynced[conflicted], .refused)
        try library.store.writeSyncTables { tables in
            let row = try XCTUnwrap(tables.builtVersion(branch.itemID))
            try tables.deleteOutbound(sequence: row.sequence)
            try tables.saveBuilt(row.value, itemID: branch.itemID)
        }
        XCTAssertEqual(try status(library, macs).notSynced[conflicted], .refused)

        // A row that does not open hides nothing else.
        try damage(library, send.itemID)
        found = try status(library, macs)
        XCTAssertEqual(found.unreadableCount, 1)
        XCTAssertEqual(found.notSynced, [aside: .awaitsDecision, conflicted: .refused])
    }

    /// What is deleted is no part of the progress.
    func testTheProgressCountsWhatIsThere() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        _ = try remoteCredential(library, macs, "SYNTHETIC-THEIRS")
        try receive(library, macs, try group(macs, "B", Macs.id("team"), ["B": 3], "SYNTHETIC-TEAM"),
                    try group(macs, "B", Macs.id("no team"), ["B": 4], "SYNTHETIC-GONE", present: false),
                    try macs.item("B", Macs.id("gone"), ["B": 5], content: nil))
        try library.create("SYNTHETIC-MINE", .ask)
        let deleted = try library.create("SYNTHETIC-DELETED", .ask)
        try build(library, macs)
        try vault.deleteTextCredential(id: deleted, using: .allow)
        try vault.permanentlyDeleteRecycledTextCredential(id: deleted, using: .allow)
        let status = try status(library, macs)
        XCTAssertEqual([status.confirmedCount, status.itemCount], [2, 3])
    }

    // MARK: A confirmation

    /// CloudKit's answer counts only under the permit that the send ran under. The marker of the record that it replaced goes.
    func testAConfirmationNeedsItsPermit() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault, access = DeviceUpgradeAccess(enabled: true)
        try library.create("SYNTHETIC-ONE", .ask)
        let version = try XCTUnwrap(build(library, macs).first)
        try setAside(library, version.itemID, ignored: true)
        func confirm(_ digest: SyncDigest, _ permit: SyncPermit) throws -> Bool {
            try vault.confirmSyncVersion(itemID: version.itemID, digest: digest, wrapEpoch: 1, systemFields: Data([9]), permit: permit)
        }
        let ended = SyncPermit(try access.permit(), libraryID: library.libraryID, userRecordName: "synthetic-account")
        access.invalidateAccount()
        XCTAssertThrowsError(try confirm(version.digest, ended)) { XCTAssertEqual($0 as? SyncTransportError, .stalePermit) }
        let permit = try library.fetchPermit
        XCTAssertFalse(try confirm(Macs.digest("another version"), permit))
        XCTAssertEqual(try vault.syncBuiltVersions().count, 1)
        XCTAssertEqual(try vault.syncSetAsideRecords().count, 1)
        XCTAssertTrue(try confirm(version.digest, permit))
        XCTAssertEqual(try vault.syncBuiltVersions().count, 0)
        XCTAssertEqual(try vault.syncSetAsideRecords().count, 0)
        XCTAssertEqual(try vault.syncServerRecord(itemID: version.itemID)?.systemFields, Data([9]))
    }
}
