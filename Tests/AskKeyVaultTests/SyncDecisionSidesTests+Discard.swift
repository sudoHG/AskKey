import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// This Mac's side of a hold is what Discard then publishes, in each of its three ways, and `discardDeletes` says when that is
/// a deletion.
extension SyncDecisionSidesTests {
    /// Reads the side, discards, and compares what is built for the credential's item with it. Returns what was built.
    @discardableResult
    private func assertDiscardPublishesTheSide(_ library: SyncPermissionLibrary, _ macs: Macs, deletes: Bool, _ message: String,
                                               line: UInt = #line) throws -> SyncItemVersion {
        let hold = try hold(library, line: line), item = hold.originID ?? hold.itemID, allowRemote = library.vault.syncCapture().allowRemote
        let side = try library.store.readSyncTables { tables -> BackupSnapshot.Credential? in
            let open = try XCTUnwrap(try library.store.openSyncHold(tables, itemID: hold.itemID, digest: hold.digest))
            let record = try tables.itemRecord(item) ?? SyncItemRecord(itemID: item, kind: .credential)
            return try library.store.syncDiscardSide(tables, of: open.held.version, on: record, allowRemote: allowRemote)
        }
        let sides = try XCTUnwrap(try library.vault.revealSyncSides(of: hold, using: .allow), message, line: line)
        XCTAssertEqual(hold.discardDeletes, deletes, message, line: line)
        XCTAssertEqual([side == nil, sides.thisMac == nil], [deletes, deletes], message, line: line)
        try decideHold(library, hold, .discard)
        let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, message, line: line)
        XCTAssertEqual(built.contentFormat == SyncItemVersion.tombstoneFormat, deletes, message, line: line)
        guard !deletes, let side, let shown = sides.thisMac else { return built }
        let published = try object(built.content)
        // Encoded once more, because an object keeps less of a time than a date in memory.
        XCTAssertEqual(try object(SyncObjectCoding.encode(side)), published, message, line: line)
        XCTAssertEqual([shown.name, shown.value], [published.name, text(published)], message, line: line)
        XCTAssertEqual(shown.permission, published.permission, message, line: line)
        return built
    }

    private func text(_ credential: BackupSnapshot.Credential) -> String? {
        if case .text(let text)? = credential.components.first?.value { text } else { nil }
    }

    /// B's version of a credential of A's, or of B's own, that is held at B's removal: withdrawn from here, or one that only
    /// arrives then. What this Mac waits to send meets it, as a pending change or as a version that is built already.
    func testDiscardOfAHeldVersionPublishesTheSideShown() async throws {
        typealias Waiting = (SyncPermissionLibrary, String) throws -> Void
        let name = "SYNTHETIC-HELD"
        let waiting: [(what: String, deletes: Bool, change: Waiting?)] = [
            ("nothing", false, nil),
            ("an edit", false, { library, id in
                _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-OWN", value: "synthetic-here", permission: .allowed),
                                                           using: .allow)
            }),
            ("a deletion", true, { try self.deleteForGood($0, $1) }),
            ("Allow", false, { try $0.vault.updateCredentialPermission(id: $1, permission: .allowed, using: .allow) }),
            ("Hidden", false, { try $0.vault.updateCredentialPermission(id: $1, permission: .hidden, using: .allow) }),
            ("the Recycle Bin", false, { try $0.vault.deleteTextCredential(id: $1, using: .allow) }),
            ("an edit, then Hidden", false, { library, id in
                try self.edit(library, id, name)
                try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            })
        ]
        for (what, deletes, change) in waiting {
            let steps: [Bool] = change == nil ? [false] : [false, true]
            for isWithdrawn in [true, false] {
                for isBuilt in steps {
                    let message = "\(what), withdrawn: \(isWithdrawn), built: \(isBuilt)"
                    let (library, macs) = try await makeMember(), item = Macs.id("held")
                    let first = try macs.item("A", item, ["A": 3], content: Macs.credential(name, value: "synthetic-a"))
                    let removed = try macs.item("B", item, isWithdrawn ? ["A": 3, "B": 1] : ["A": 2, "B": 1], content: Macs.credential(
                        "SYNTHETIC-THEIRS", value: "synthetic-b"))
                    XCTAssertEqual(try receive(library, macs, first), [.applied], message)
                    if isWithdrawn { XCTAssertEqual(try receive(library, macs, removed), [.applied], message) }
                    try change?(library, try credentialID(library, item))
                    if isBuilt { XCTAssertEqual(try build(library, macs).count, 1, message) }
                    try await macs.remove("B", by: "A")
                    if isWithdrawn { try depart(library, macs) } else { XCTAssertEqual(try receive(library, macs, removed), [.held], message) }
                    let built = try assertDiscardPublishesTheSide(library, macs, deletes: deletes, message)
                    try assertFresh(built, over: [first.version.vector, removed.version.vector], macs)
                }
            }
        }
    }

    /// The version before, of a Mac that is still a member, is what comes back, and with none the credential is deleted on
    /// every Mac. When the Mac that wrote it is removed later, Discard comes to delete, so the hold as the person saw it
    /// before decides nothing any more.
    func testDiscardWithoutAnEarlierVersionDeletes() async throws {
        for hasEarlier in [true, false] {
            for isWithdrawn in [true, false] {
                let message = "earlier: \(hasEarlier), withdrawn: \(isWithdrawn)"
                let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), item = Macs.id("earlier")
                let writer = hasEarlier ? "A" : "C"
                let earlier = try macs.item(writer, item, [writer: 1], content: Macs.credential("SYNTHETIC-EARLIER", value: "synthetic-a"))
                let removed = try macs.item("B", item, [writer: 1, "B": 1], content: Macs.credential("SYNTHETIC-EARLIER", value: "synthetic-b"))
                if hasEarlier || isWithdrawn { try receive(library, macs, earlier) }
                if isWithdrawn { XCTAssertEqual(try receive(library, macs, removed), [.applied], message) }
                try await macs.remove("B", by: "A")
                try depart(library, macs)
                if !isWithdrawn { XCTAssertEqual(try receive(library, macs, removed), [.held], message) }
                let seen = try hold(library)
                XCTAssertEqual([seen.isWithdrawn, seen.discardDeletes], [isWithdrawn, !hasEarlier && !isWithdrawn], message)
                try await macs.remove("C", by: "A")
                try depart(library, macs)
                if isWithdrawn, !hasEarlier {
                    assertChanged(library, seen, message)
                } else {
                    XCTAssertEqual(try hold(library), seen, message)
                }
                try assertDiscardPublishesTheSide(library, macs, deletes: !hasEarlier, message)
                if isWithdrawn, !hasEarlier { XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.name), ["SYNTHETIC-EARLIER"]) }
            }
        }
    }

    /// This Mac's own branch, whose other side is held once B is removed: Discard resolves it as Keep This Mac's. Without Use
    /// Allow from other Macs the side carries the permission that this Mac's version has.
    func testDiscardForThisMacsBranchPublishesTheSideShown() async throws {
        for allowsRemote in [true, false] {
            for isHidden in [false, true] {
                let message = "hidden: \(isHidden), allows remote: \(allowsRemote)"
                let (library, macs) = try await makeMember(allowRemote: allowsRemote), item = Macs.id("own branch")
                XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-OWN"))), [.applied])
                let id = try credentialID(library, item)
                _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-OWN", value: "synthetic-local", permission: .allowed),
                                                           using: .allow)
                let theirs = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential("SYNTHETIC-OWN", value: "synthetic-b"))
                XCTAssertEqual(try receive(library, macs, theirs), [.conflict], message)
                try send(library, macs)
                if isHidden { try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow) }
                try await macs.remove("B", by: "A")
                try depart(library, macs)
                XCTAssertEqual(try library.vault.syncConflicts(), [], message)
                let resolution = try assertDiscardPublishesTheSide(library, macs, deletes: false, message)
                XCTAssertTrue(resolution.resolves.contains(theirs.version.digest), message)
            }
        }
    }

    /// B's branch of a credential of A's: Discard is Keep This Mac's, or, once this Mac has deleted the credential, Accept the
    /// Deletion.
    func testDiscardOfAHeldBranchPublishesTheSideShown() async throws {
        for allowsRemote in [true, false] {
            for change in ["nothing", "an edit", "Hidden", "a deletion", "a sent deletion"] {
                let message = "\(change), allows remote: \(allowsRemote)", deletes = change.hasSuffix("deletion")
                let (library, macs) = try await makeMember(allowRemote: allowsRemote), item = Macs.id("original")
                XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
                    "SYNTHETIC-ORIGINAL", value: "synthetic-a", permission: .allowed))), [.applied])
                let id = try credentialID(library, item)
                switch change {
                case "an edit": try edit(library, id, "SYNTHETIC-ORIGINAL")
                case "Hidden": try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
                case "nothing": break
                default: try deleteForGood(library, id)
                }
                if change == "a sent deletion" { try send(library, macs) }
                try await macs.remove("B", by: "A")
                XCTAssertEqual(try receive(library, macs, try macs.item("B", Macs.id("branch"), ["B": 1], kind: .branch, origin: item,
                                                                        content: Macs.credential("SYNTHETIC-ORIGINAL", value: "synthetic-b"))),
                               [.held], message)
                try assertDiscardPublishesTheSide(library, macs, deletes: deletes, message)
            }
        }
    }
}
